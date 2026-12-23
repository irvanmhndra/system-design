# How fast, and why.   ruby script/bench.rb     uses ports 8165 to 8168
require_relative "processes"

processes = Processes.new(8165)
now = -> { MiniKafka.now }
number = ->(value) { value.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse }
dice = Random.new(1)
texts = Array.new(10_000) { JSON.generate({ "id" => dice.hex(8), "customer" => "customer-#{dice.rand(5000)}", "eats" => %w[nasi-goreng sate bakso gado-gado].sample(random: dice), "rupiah" => dice.rand(15..60) * 1000, "table" => dice.rand(40) }).ljust(100) }
text = texts.first

begin
  processes.start_all
  cluster = MiniKafka::Cluster.new(processes.addresses)
  count = 300_000
  puts "%-52s %12s %10s" % [ "#{100} bytes for each record, 3 partitions, 3 copies", "records/s", "MB/s" ]
  show = ->(name, records, seconds) { puts "%-52s %12s %10.1f" % [ name, number.(records / seconds), records * 100 / seconds / 1e6 ] }

  cluster.create_topic("single", partitions: 1)
  producer = MiniKafka::Producer.new(processes.addresses)
  producer.send("single", text).offset
  started = now.call
  alone = 0
  while now.call - started < 2
    producer.send("single", text).offset
    alone += 1
  end
  show.("one after the other, each waits for its answer", alone, now.call - started)
  producer.close

  { "one-ack" => { acks: 1 }, "all" => { acks: :all }, "compressed" => { acks: :all, compress: true } }.each do |topic, settings|
    cluster.create_topic(topic, partitions: 3)
    producer = MiniKafka::Producer.new(processes.addresses, **settings)
    3.times { |i| producer.send(topic, "warm", partition: i).offset }
    started = now.call
    count.times { |i| producer.send(topic, texts[i % texts.size]) }
    producer.close
    show.({ "one-ack" => "batches, the leader's word is enough (acks: 1)", "all" => "batches, committed (acks: all)", "compressed" => "batches, committed, compressed" }[topic], count, now.call - started)
  end

  consumer = MiniKafka::Consumer.new(processes.addresses, group: "bench", topics: "all", max_bytes: 2 << 20)
  sleep 0.05 until consumer.poll(0.1).any?
  started = now.call
  read = 0
  while read < count * 0.8 && now.call - started < 20
    read += consumer.poll(1).size
  end
  show.("one consumer", read, now.call - started)
  consumer.close

  size = ->(topic) { Dir["#{processes.dir}/1/#{topic}-*/*.log"].sum { |path| File.size(path) } }
  puts "on each disk: #{size.('all') / 1_000_000} MB, compressed #{(size.('compressed') / 1e6).round(1)} MB"
ensure
  processes.close("KILL")
  FileUtils.rm_rf(processes.dir)
end
