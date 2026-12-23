# Three brokers and the controller's rules, without network and with a clock that the test turns.
RSpec.describe "Replication" do
  SESSION = 3.0
  LAG = 1.0

  Node = Struct.new(:id, :incarnation, :partition, :mode) # mode: up, down, frozen (hears and says nothing)

  before do
    @now = 0.0
    @nodes = {}
    @state = MiniKafka::State.new(session: SESSION)
    [ 1, 2, 3 ].each do |id|
      @state.seen(id, "#{id}a", "h", id, 0)
      @nodes[id] = Node.new(id, "#{id}a", open_partition(id), :up)
    end
    @state.create_topic("t", partitions: 1)
    tell_all
  end

  def open_partition(id) = MiniKafka::Partition.new("t", 0, id, MiniKafka::Log.new(File.join(@dir, id.to_s), segment_bytes: 2000))
  def topic = @state.data["topics"]["t"]
  def leader = @nodes[@state.partition("t", 0)["leader"]]
  def isr = @state.partition("t", 0)["isr"].sort
  def up = @nodes.values.select { |node| node.mode == :up }
  def tell(node) = node.partition.update(JSON.parse(JSON.generate(topic["partitions"][0])), topic["min_isr"], @now)
  def tell_all = up.each { |node| tell(node) }

  def beat(node)
    @state.seen(node.id, node.incarnation, "h", node.id, @now)
    tell(node)
  end

  def fetch(node)
    question = node.partition.question or return
    from = @nodes[node.partition.leader]
    return unless from.mode == :up

    answer = from.partition.read_as_follower(node.id, question["offset"], question["epoch"], question["last_epoch"], 400, @now)
    node.partition.follow(question["epoch"], answer)
  rescue MiniKafka::Refused
    nil
  end

  def ask(node, lost: false)
    wish = node.partition.isr_wish(@now, LAG) or return
    answer = @state.alter_isr(node.id, wish)
    node.partition.update(JSON.parse(JSON.generate(answer)), topic["min_isr"], @now) unless lost
  end

  def produce(node, value, all: true, **) = node.partition.produce(MiniKafka::Batch.build([ [ nil, value ] ], **), all:)

  def values(node, committed: false)
    log = node.partition.log
    limit = committed ? node.partition.committed : log.end_offset
    offset, all = log.start_offset, []
    while offset < limit
      MiniKafka::Batch.each(log.read(offset, 9999, limit)) { |bytes, info| (all.concat(MiniKafka::Batch.records(bytes, info).map(&:last)); offset = info.next_offset) }
    end
    all
  end

  def restart(node)
    node.partition.close
    node.incarnation += "x"
    node.partition = open_partition(node.id)
    node.mode = :up
    beat(node)
  end

  # Everybody does everything a few times.
  def settle(rounds = 60)
    rounds.times do
      @now += 0.1
      up.each { |node| beat(node) }
      @state.tick(@now)
      tell_all
      up.each { |node| 3.times { fetch(node) } }
      up.each { |node| ask(node) }
    end
  end

  it "commits what all in sync have" do
    one = leader
    produce(one, "a")
    others = @nodes.values - [ one ]
    expect(one.partition.committed).to eq(0)
    fetch(others[0])
    fetch(others[0])
    expect(one.partition.committed).to eq(0)
    fetch(others[1])
    expect(one.partition.read(0, 999)).to eq("")
    expect(one.partition.committed).to eq(0) # it was given, but nobody knows if it arrived
    fetch(others[1])
    expect(one.partition.committed).to eq(1)
    fetch(others[1])
    expect(others[1].partition.committed).to eq(1)
    expect(one.partition.read(0, 999)).to eq(one.partition.log.read(0, 999))
    expect { others[0].partition.read(0, 999) }.to raise_error(MiniKafka::Refused, "not leader")
    expect { produce(others[0], "x") }.to raise_error(MiniKafka::Refused, "not leader")
  end

  it "goes on without a slow one, but not alone" do
    one = leader
    slow, other = @nodes.values - [ one ]
    slow.mode = :frozen
    produce(one, "a")
    2.times { fetch(other) }
    expect(one.partition.committed).to eq(0)
    @now += 0.9
    fetch(other)
    @now += 0.3
    ask(one)
    expect(isr).to eq([ one.id, other.id ].sort)
    expect(one.partition.committed).to eq(1)
    other.mode = :frozen
    @now += 2
    ask(one)
    expect(isr).to eq([ one.id ])
    expect { produce(one, "b") }.to raise_error(MiniKafka::Refused, /only 1 in sync/)
    produce(one, "b", all: false)
    expect(one.partition.committed).to eq(1)
    slow.mode = other.mode = :up
    settle(20)
    expect(isr).to eq([ 1, 2, 3 ])
    expect(@nodes.values.map { |node| values(node, committed: true) }).to eq([ %w[a b] ] * 3)
  end

  it "counts one that joins before the controller has answered" do
    one = leader
    joins, other = @nodes.values - [ one ]
    joins.mode = :frozen
    @now += 1.5
    fetch(other)
    ask(one)
    joins.mode = :up
    tell(joins)
    fetch(joins)
    ask(one, lost: true) # the controller has it, the leader doesn't know
    expect(isr).to eq([ 1, 2, 3 ])
    produce(one, "a")
    2.times { fetch(other) }
    expect(one.partition.committed).to eq(0)
    2.times { fetch(joins) }
    expect(one.partition.committed).to eq(1)
  end

  it "takes back what an old leader had alone" do
    old = leader
    produce(old, "a")
    settle(3)
    produce(old, "lost", all: false)
    produce(old, "lost too", all: false)
    old.mode = :frozen
    settle(40)
    new = leader
    expect(new.id).not_to eq(old.id)
    produce(new, "b")
    settle(3)
    # It wakes up and still thinks it leads.
    old.mode = :up
    produce(old, "never", all: true)
    expect(old.partition.committed).to eq(1)
    settle(10)
    expect(@nodes.values.map { |node| values(node, committed: true) }).to eq([ %w[a b] ] * 3)
    settle(60)
    expect(leader.id).to eq(@state.partition("t", 0)["replicas"].first) # and it leads again
  end

  it "keeps a batch once, however often and to whom it is sent" do
    one = leader
    first = produce(one, "a", producer: 5, sequence: 0)
    expect(produce(one, "a", producer: 5, sequence: 0)).to eq(first)
    expect { produce(one, "c", producer: 5, sequence: 2) }.to raise_error(MiniKafka::Refused, /expected 1/)
    settle(3)
    one.mode = :frozen
    settle(40)
    expect(produce(leader, "a", producer: 5, sequence: 0)[0]).to eq(0) # the new leader knows it from its log
    produce(leader, "b", producer: 5, sequence: 1)
    expect(values(leader)).to eq(%w[a b])
    expect { leader.partition.produce("x" * 100, all: true) }.to raise_error(MiniKafka::Refused, "invalid batch")
  end

  it "ignores what comes too late" do
    one = leader
    third, other = @state.partition("t", 0)["replicas"].drop(1).map { |id| @nodes[id] }
    produce(one, "a")
    question = other.partition.question
    answer = one.partition.read_as_follower(other.id, question["offset"], question["epoch"], question["last_epoch"], 999, 0)
    wish = { "topic" => "t", "partition" => 0, "epoch" => 0, "version" => 0, "isr" => [ one.id ] }
    restart(one) # another one leads now
    tell_all
    other.partition.follow(question["epoch"], answer)
    expect(leader).to eq(third)
    expect(other.partition.log.end_offset).to eq(0)
    before = @state.partition("t", 0).dup
    expect(@state.alter_isr(leader.id, wish)).to eq(before)
    now = wish.merge("epoch" => before["epoch"], "version" => before["version"])
    @state.alter_isr(leader.id, now.merge("isr" => [ leader.id ]))
    expect(@state.alter_isr(leader.id, now.merge("isr" => [ 1, 2, 3 ]))["isr"]).to eq([ leader.id ])
    expect(third.partition.epoch).to eq(before["epoch"])
  end

  it "lets nobody in who is behind or dead" do
    one = leader
    late, other = @nodes.values - [ one ]
    late.mode = :down
    settle(50)
    20.times { |i| produce(one, "v#{i}" * 30) }
    settle(5)
    late.mode = :up
    beat(late)
    # A new term: everybody counts as just seen, and it asks from far behind.
    @state.seen(other.id, "new", "h", other.id, @now)
    one.partition.update(@state.partition("t", 0).merge("version" => 999, "epoch" => 50), 2, @now)
    question = late.partition.question
    one.partition.read_as_follower(late.id, question["offset"], 50, question["last_epoch"], 10, @now)
    expect(one.partition.isr_wish(@now, LAG).to_h["isr"].to_a).not_to include(late.id)

    now = @state.partition("t", 0)
    settle(50)
    late.mode = :down
    settle(50)
    now = @state.partition("t", 0)
    refused = @state.alter_isr(now["leader"], { "topic" => "t", "partition" => 0, "epoch" => now["epoch"], "version" => now["version"], "isr" => [ 1, 2, 3 ] })
    expect(refused["isr"]).not_to include(late.id)
  end

  it "waits for the last one that has everything" do
    produce(leader, "a")
    settle(3)
    first = leader
    others = @nodes.values - [ first ]
    others.each { |node| node.mode = :down }
    settle(50)
    expect(isr).to eq([ first.id ])
    first.mode = :down
    others.each { |node| restart(node) }
    settle(50)
    expect(@state.partition("t", 0)).to include("leader" => nil, "isr" => [ first.id ])
    restart(first)
    settle(20)
    expect(isr).to eq([ 1, 2, 3 ])
    expect(values(leader, committed: true)).to eq([ "a" ])
  end

  it "doesn't trust a broker that was away for a moment" do
    one = leader
    epoch = @state.partition("t", 0)["epoch"]
    restart(one)
    expect(isr).not_to include(one.id)
    expect(@state.partition("t", 0)["epoch"]).to be > epoch
  end

  it "starts a copy anew when the leader has deleted the beginning" do
    late = (@nodes.values - [ leader ]).first
    late.mode = :down
    settle(50)
    60.times { |i| produce(leader, "v#{i}" * 20) }
    settle(10)
    (@nodes.values - [ late ]).each { |node| node.partition.clean({ "bytes" => 2000 }, 0) }
    start = leader.partition.log.start_offset
    expect(start).to be > 0
    restart(late)
    settle(20)
    expect([ late.partition.log.start_offset, late.partition.log.end_offset ]).to eq([ start, 60 ])
    expect(isr).to eq([ 1, 2, 3 ])
  end

  it "blames nobody when the controller itself slept" do
    @state.tick(1)
    @state.tick(100)
    expect([ 1, 2, 3 ].map { |id| @state.alive?(id) }).to eq([ true ] * 3)
    [ 101, 102, 103, 104 ].each { |now| @state.tick(now) }
    expect([ 1, 2, 3 ].map { |id| @state.alive?(id) }).to eq([ false ] * 3)
  end

  it "remembers everything after the controller's restart" do
    copy = MiniKafka::State.new(JSON.parse(JSON.generate(@state.data)), now: 500, session: SESSION)
    copy.tick(500.5)
    expect(copy.data).to eq(@state.data)
  end

  it "finds the place where two logs parted, over several epochs" do
    logs = { 1 => [ 1, 1, 1, 3, 3 ], 2 => [ 1, 1, 1, 1, 1, 4 ] }.to_h do |id, epochs|
      log = MiniKafka::Log.new(File.join(@dir, "x#{id}"))
      epochs.each_with_index { |epoch, i| log.append(MiniKafka::Batch.stamp(MiniKafka::Batch.build([ [ nil, "#{epoch}-#{i}" ] ], time: 0), i, epoch)) }
      [ id, log ]
    end
    follower, leader = logs.map { |id, log| MiniKafka::Partition.new("t", 0, id, log) }
    [ follower, leader ].each { |one| one.update({ "version" => 1, "epoch" => 5, "leader" => 2, "isr" => [ 2 ], "replicas" => [ 1, 2 ] }, 1, 0) }
    4.times do
      question = follower.question
      follower.follow(5, leader.read_as_follower(1, question["offset"], 5, question["last_epoch"], 9999, 0))
    end
    expect(logs[1].read(0, 9999)).to eq(logs[2].read(0, 9999))
  end

  # A question or an answer on its way, as long as it likes.
  def fetch_slowly(node, random)
    from, question, answer = @way[node.id]
    if question.nil?
      question = node.partition.question and @way[node.id] = [ node.partition.leader, question ]
    elsif random.rand < 0.05
      @way.delete(node.id)
    elsif answer.nil?
      return if @nodes[from].mode != :up

      @way[node.id][2] = @nodes[from].partition.read_as_follower(node.id, question["offset"], question["epoch"], question["last_epoch"], 400, @now)
    else
      @way.delete(node.id)
      node.partition.follow(question["epoch"], answer)
    end
  rescue MiniKafka::Refused
    @way.delete(node.id)
  end

  def check_copies
    now = @state.partition("t", 0)
    @nodes.each_value do |one|
      expect(one.partition.committed).to be_between(@before.fetch(one.partition, 0), one.partition.log.end_offset)
      @before[one.partition] = one.partition.committed
      next unless one.partition.leader? && one.partition.epoch == now["epoch"]

      now["isr"].each { |id| expect(@nodes[id].partition.log.end_offset).to be >= one.partition.committed }
    end
  end

  # The one promise: what was committed stays, in the same place, whatever happens.
  8.times do |i|
    it "never loses a committed record, chaos #{i + 1}" do
      seed = RSpec.configuration.seed * 10 + i
      random = Random.new(seed)
      truth = [] # by offset, as soon as any leader said that it is committed
      number = 0
      @way = {}
      @before = {}.compare_by_identity
      news = []
      2500.times do |step|
        @now += random.rand * 0.15
        node = @nodes.values.sample(random:)
        case random.rand(100)
        when 0 then node.mode = :down if node.mode == :up && random.rand < 0.4
        when 1 then node.mode = :frozen if node.mode == :up && random.rand < 0.6
        when 2..5
          (@way.delete(node.id); restart(node)) if node.mode == :down
          node.mode = :up if node.mode == :frozen
        when 6..28
          if node.mode == :up
            beat(node)
            news << JSON.parse(JSON.generate(topic["partitions"][0]))
          end
        when 29..30 then node.partition.update(news.last(20).sample(random:), topic["min_isr"], @now) if node.mode == :up && news.any? # old news
        when 31..40 then @state.tick(@now)
        when 41..48 then ask(node, lost: random.rand < 0.3) if node.mode == :up
        when 49..69
          if node.mode == :up && node.partition.leader?
            begin
              produce(node, "#{number += 1}", all: random.rand < 0.7)
            rescue MiniKafka::Refused
              nil
            end
          end
        else fetch_slowly(node, random) if node.mode == :up
        end
        check_copies
        @nodes.each_value do |one|
          next if one.mode == :down || !one.partition.leader?

          seen = values(one, committed: true)
          both = [ seen.size, truth.size ].min
          expect(seen.first(both)).to eq(truth.first(both)), "seed #{seed}, step #{step}: broker #{one.id} has something else"
          truth = seen if seen.size > truth.size
        end
      end
      @nodes.each_value { |one| one.mode == :down ? restart(one) : one.mode = :up }
      settle
      expect(@nodes.values.map { |one| one.partition.log.epochs }.uniq.size).to eq(1)
      expect(@nodes.values.map { |one| one.partition.log.end_offset }.uniq.size).to eq(1)
      all = @nodes.values.map { |one| values(one, committed: true) }
      expect(all.uniq.size).to eq(1)
      expect(all[0].first(truth.size)).to eq(truth)
      expect(isr).to eq([ 1, 2, 3 ])
      expect(truth.size).to be > 5
    end
  end
end
