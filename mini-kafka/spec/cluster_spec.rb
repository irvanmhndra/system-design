# The real thing: three brokers and a controller, talking over TCP. Only the processes are missing.
RSpec.describe "Cluster" do
  before do
    @controller = MiniKafka::Controller.new("#{@dir}/c", port: 0, session: 0.8)
    @brokers = {}
    @open = []
    [ 1, 2, 3 ].each { |id| start(id) }
    eventually { MiniKafka::Cluster.new(addresses).metadata["brokers"].size == 3 }
  end

  after do
    @open.each { |one| one.close rescue nil }
    @brokers.each_value(&:close)
    @controller.close
  end

  def start(id) = @brokers[id] = MiniKafka::Broker.new(id, "#{@dir}/#{id}", port: 0, controller: @controller.port, session: 0.8, lag: 0.6, segment_bytes: 20_000, on_failure: ->(error) { raise error })
  def stop(id) = @brokers.delete(id).close
  def addresses = @brokers.values.map { |broker| "127.0.0.1:#{broker.port}" }.join(",")
  def cluster = MiniKafka::Cluster.new(addresses)
  def producer(**) = MiniKafka::Producer.new(addresses, **).tap { |one| @open << one }
  def consumer(group = "g", topics = "t", **) = MiniKafka::Consumer.new(addresses, group:, topics:, **).tap { |one| @open << one }

  def eventually(seconds = 8)
    limit = MiniKafka.now + seconds
    until (result = yield)
      raise "it never happened" if MiniKafka.now > limit

      sleep 0.05
    end
    result
  end

  def read(one, count, seconds = 8)
    found = []
    limit = MiniKafka.now + seconds
    (found.concat(one.poll(0.2)) && one.commit) while found.size < count && MiniKafka.now < limit
    found
  end

  def ask(broker, request, body = "".b)
    connection = MiniKafka::Connection.new("127.0.0.1", broker.port)
    connection.call(request, body)[0]
  ensure
    connection&.close
  end

  it "delivers in order for each key, and a group goes on where it was" do
    cluster.create_topic("t", partitions: 3)
    out = producer(compress: true)
    receipts = Array.new(300) { |i| out.send("t", "v#{i}", key: "k#{i % 7}") }
    expect(receipts.map { |one| [ one.partition, one.offset ] }.uniq.size).to eq(300)
    first = consumer
    got = read(first, 300)
    expect(got.map(&:value)).to match_array(Array.new(300) { |i| "v#{i}" })
    got.group_by(&:key).each_value { |records| expect(records.map { |record| record.value[1..].to_i }).to eq(records.map { |record| record.value[1..].to_i }.sort) }
    first.close
    out.send("t", "more", key: "k1").offset
    expect(read(consumer, 1).map(&:value)).to eq([ "more" ])
    expect(read(consumer("other"), 301).size).to eq(301) # another group has its own place
  end

  it "survives the death of a leader" do
    cluster.create_topic("t", partitions: 1)
    out = producer
    out.send("t", "before").offset
    leader = cluster.leader("t", 0)
    stop(leader)
    expect(out.send("t", "after").offset).to eq(1)
    expect(read(consumer, 2).map(&:value)).to eq(%w[before after])
    start(leader)
    eventually { cluster.partitions("t")[0]["isr"].size == 3 }
  end

  it "divides the partitions, and somebody takes over" do
    cluster.create_topic("t", partitions: 4)
    a, b = consumer, consumer
    eventually { [ a, b ].each { |one| one.poll(0.05) }.map { |one| one.assigned.size } == [ 2, 2 ] }
    expect((a.assigned + b.assigned).sort).to eq(Array.new(4) { |i| [ "t", i ] })
    a.drop_everything # no goodbye
    eventually { b.poll(0.05) && b.assigned.size == 4 }
    # The dead one wakes up: nothing it does counts.
    a.instance_variable_get(:@positions).transform_values! { 77 }
    expect(a.commit).to be(false)
    a.poll(0.3)
    expect(cluster_offsets("g").map(&:last)).not_to include(77)
  end

  it "doesn't go on from an old place after a long sleep" do
    cluster.create_topic("t", partitions: 1)
    out = producer
    5.times { |i| out.send("t", "v#{i}").offset }
    sleeper = consumer
    expect(read(sleeper, 5).size).to eq(5)
    sleep 1 # longer than the session; meanwhile somebody else does more and leaves
    5.times { |i| out.send("t", "w#{i}").offset }
    other = consumer
    expect(read(other, 5).size).to eq(5)
    other.close
    expect(sleeper.poll(1.5).map(&:value)).to eq([])
  end

  it "doesn't wait forever for a broker that says nothing" do
    cluster.create_topic("t", partitions: 1)
    producer.send("t", "v").offset
    one = consumer
    mute = TCPServer.new("127.0.0.1", 0)
    leader = cluster.leader("t", 0)
    allow(MiniKafka::Connection).to receive(:new).and_wrap_original do |original, host, port, **settings|
      frozen = !@was && port == @brokers[leader].port && caller.any? { |line| line.include?("consumer.rb") && line.include?("ask") }
      @was ||= frozen
      original.call(host, frozen ? mute.addr[1] : port, **settings)
    end
    expect(read(one, 1).size).to eq(1)
    expect(@was).to be(true)
    mute.close
  end

  it "calls committed only what others have, too" do
    cluster.create_topic("t", partitions: 1)
    producer.send("t", "a").offset
    leader = cluster.leader("t", 0)
    stop((@brokers.keys - [ leader ]).first)
    # Nobody has noticed yet that one is missing.
    ask = { "api" => "produce", "topic" => "t", "partition" => 0, "timeout_ms" => 100 }
    expect { ask(@brokers[leader], ask, MiniKafka::Batch.build([ [ nil, "b" ] ])) }.to raise_error(MiniKafka::Refused, "timeout")
    expect(ask(@brokers[leader], ask.merge("acks" => 1), MiniKafka::Batch.build([ [ nil, "c" ] ]))).to eq({ "offset" => 2 })
  end

  it "begins in the middle of a batch" do
    cluster.create_topic("t", partitions: 1)
    ask(@brokers[cluster.leader("t", 0)], { "api" => "produce", "topic" => "t", "partition" => 0, "timeout_ms" => 2000 }, MiniKafka::Batch.build(%w[a b c].map { |value| [ nil, value ] }))
    one = consumer
    allow(one).to receive(:start) { |parts| parts.each { |part| one.instance_variable_get(:@positions)[part] = 1 } }
    expect(read(one, 2).map { |record| [ record.offset, record.value ] }).to eq([ [ 1, "b" ], [ 2, "c" ] ])
  end

  it "reads the offsets again when it becomes coordinator again" do
    part = MiniKafka::Partition.new(MiniKafka::OFFSETS, 0, 1, MiniKafka::Log.new("#{@dir}/offsets"))
    state = { "version" => 1, "epoch" => 1, "leader" => 1, "isr" => [ 1 ], "replicas" => [ 1 ] }
    part.update(state, 1, 0)
    before = @brokers[1].send(:coordinator_of, part)
    expect(@brokers[1].send(:coordinator_of, part)).to equal(before)
    part.produce(MiniKafka::Batch.build([ [ '["g","t",0]', "7" ] ]), all: true) # by somebody else, meanwhile
    part.update(state.merge("version" => 2, "epoch" => 2), 1, 0)
    expect(@brokers[1].send(:coordinator_of, part).offsets("g")).to eq([ [ "t", 0, 7 ] ])
  end

  def cluster_offsets(group) = @brokers.values.flat_map { |broker| ask(broker, { "api" => "groups" })["groups"] }.find { |one| one["group"] == group }["offsets"]

  it "keeps the group's place when its coordinator dies" do
    cluster.create_topic("t", partitions: 1)
    out = producer
    5.times { |i| out.send("t", "v#{i}").offset }
    one = consumer
    expect(read(one, 5).size).to eq(5)
    count = cluster.partitions(MiniKafka::OFFSETS).size
    stop(cluster.leader(MiniKafka::OFFSETS, Zlib.crc32("g") % count))
    out.send("t", "last").offset
    expect(read(one, 1).map(&:value)).to eq([ "last" ])
  end

  it "goes on with the oldest there is, when too much was deleted" do
    cluster.create_topic("t", partitions: 1, retention: { bytes: 20_000 })
    out = producer
    50.times { |i| out.send("t", "#{i} #{'x' * 2000}").offset }
    start = eventually { ask(@brokers[cluster.leader("t", 0)], { "api" => "describe" })["partitions"].find { |one| one["topic"] == "t" }["start"].then { |offset| offset if offset > 20 } }
    expect(read(consumer, 50 - start).map(&:offset)).to eq((start..49).to_a)
  end

  it "reads only what is new, if asked to" do
    cluster.create_topic("t", partitions: 1)
    out = producer
    out.send("t", "old").offset
    one = consumer(from: :latest)
    eventually { one.poll(0.05) && one.assigned.any? }
    out.send("t", "new")
    expect(read(one, 1).map(&:value)).to eq([ "new" ])
  end

  it "says what is wrong" do
    expect { producer.send("nope", "x") }.to raise_error(MiniKafka::Refused, "unknown topic")
    [ "", "..", "a/b", "x" * 101, nil ].each { |name| expect { cluster.any({ "api" => "create_topic", "topic" => name, "partitions" => 1 }) }.to raise_error(MiniKafka::Refused) }
    [ { partitions: 0 }, { partitions: "3" }, { partitions: 1, replicas: 4 }, { partitions: 1, min_isr: 9 }, { partitions: 1, retention: { size: 1 } } ].each do |bad|
      expect { cluster.any({ "api" => "create_topic", "topic" => "t", **bad.transform_keys(&:to_s) }) }.to raise_error(MiniKafka::Refused), bad.to_s
    end
    cluster.create_topic("t", partitions: 1)
    expect { cluster.create_topic("t", partitions: 1) }.to raise_error(MiniKafka::Refused, "topic exists")
    consumer.poll(0.3)
    batch = MiniKafka::Batch.build([ [ nil, "x" ] ])
    leader = @brokers[cluster.leader("t", 0)]
    expect { ask(leader, { "api" => "produce", "topic" => "t", "partition" => 0, "timeout_ms" => 100 }, batch[0..-2]) }.to raise_error(MiniKafka::Refused, "invalid batch")
    @brokers.each_value { |broker| expect { ask(broker, { "api" => "produce", "topic" => MiniKafka::OFFSETS, "partition" => 0, "timeout_ms" => 100 }, batch) }.to raise_error(MiniKafka::Refused, /ours/) }
    expect { ask(leader, { "api" => "group_leave", "group" => "a b", "member" => "x" }) }.to raise_error(MiniKafka::Refused, "invalid")
    expect { ask(leader, { "api" => "dance" }) }.to raise_error(MiniKafka::Refused, "unknown api")
    http = TCPSocket.new("127.0.0.1", leader.port)
    http.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    expect(http.read).to eq("") rescue Errno::ECONNRESET
  end
end
