# Producers and a consumer group, while brokers, the controller and a consumer die.
# At the end every record must be where its producer was told, once, in order.
#
#   ruby script/demo.rb     uses ports 8160 to 8163
require_relative "processes"

SECONDS = 20
KEYS = 40
$stdout.sync = true
@failed = false
@processes = Processes.new(8160)
now = -> { MiniKafka.now }

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

begin
  @processes.start_all
  cluster = MiniKafka::Cluster.new(@processes.addresses)
  cluster.create_topic("t", partitions: 6)
  began = now.call
  said = ->(text) { puts "  %4.1f s: %s" % [ now.call - began, text ] }
  at = ->(second) { sleep [ began + second - now.call, 0 ].max }
  puts "4 producers, 3 consumers, 3 brokers, #{SECONDS} seconds"

  sent = Queue.new
  slowest = Queue.new
  producers = Array.new(4) do |p|
    Thread.new do
      producer = MiniKafka::Producer.new(@processes.addresses, compress: p.even?)
      numbers = Hash.new(0)
      longest = 0
      while now.call - began < SECONDS
        receipts = Array.new(20) do
          key = "k#{p * KEYS / 4 + rand(KEYS / 4)}"
          value = (numbers[key] += 1).to_s
          [ key, value, producer.send("t", value, key:) ]
        end
        asked = now.call
        receipts.each { |one| one[2].offset }
        longest = [ longest, now.call - asked ].max
        receipts.each { |one| sent << one }
        sleep 0.005
      end
      producer.close
      slowest << longest
    end
  end

  handled = Queue.new
  consumers = {}
  consume = lambda do |name|
    consumer = MiniKafka::Consumer.new(@processes.addresses, group: "g", topics: "t")
    thread = Thread.new { consumer.each { |record| handled << [ record.partition, record.offset, name ] } }
    consumers[name] = [ consumer, thread ]
  end
  %w[a b c].each(&consume)

  at.(3)
  victim = cluster.metadata(fresh: true)["topics"]["t"]["partitions"].map { |one| one["leader"] }.tally.max_by(&:last).first
  @processes.stop(victim, "KILL")
  said.("broker #{victim} killed")
  at.(5.5)
  @processes.start(victim)
  said.("broker #{victim} is back")
  at.(8)
  frozen = victim % 3 + 1
  @processes.signal(frozen, "STOP")
  said.("broker #{frozen} frozen, longer than its session. It will wake up and think it still leads")
  at.(9)
  consumers.delete("a").then { |consumer, thread| thread.kill.join && consumer.drop_everything }
  said.("consumer a is gone, without a word")
  at.(10)
  consume.("d")
  said.("consumer d comes")
  at.(13)
  @processes.signal(frozen, "CONT")
  said.("broker #{frozen} goes on")
  at.(15)
  @processes.stop(:controller, "KILL")
  said.("the controller killed")
  at.(16.5)
  @processes.start(:controller)
  said.("the controller is back")

  producers.each(&:join)
  sent = Array.new(sent.size) { sent.pop }
  puts "#{sent.size} records confirmed; the longest wait was #{Array.new(4) { slowest.pop }.max.round(1)} s"

  # Everything, as a new group sees it.
  auditor = MiniKafka::Consumer.new(@processes.addresses, group: "audit", topics: "t")
  give_up_at = now.call + 15
  log = []
  log.concat(auditor.poll(0.5)) while log.size < sent.size && now.call < give_up_at
  log.concat(auditor.poll(0.5))
  auditor.close
  done = []
  while now.call < give_up_at && done.map { |one| one.first(2) }.uniq.size < log.size
    sleep 0.2
    done << handled.pop until handled.empty?
  end
  consumers.each_value { |consumer, thread| consumer.instance_variable_set(:@closed, true) && thread.join }
  consumers.each_value { |consumer, _| consumer.close }

  places = log.to_h { |record| [ [ record.partition, record.offset ], [ record.key, record.value ] ] }
  check "every confirmed record is where its producer was told", sent.all? { |key, value, receipt| places[[ receipt.partition, receipt.offset ]] == [ key, value ] }
  check "none is there twice, although producers sent again", places.values.uniq.size == log.size && log.size == sent.size
  check "each key's records are in order", log.group_by(&:key).values.all? { |records| records.sort_by(&:offset).map { |record| record.value.to_i } == (1..records.size).to_a }
  again = done.size - done.map { |one| one.first(2) }.uniq.size
  check "the group did all #{log.size}; #{again} of them twice", done.map { |one| one.first(2) }.uniq.size == log.size

  give_up_at = now.call + 10
  sleep 0.2 until cluster.metadata(fresh: true)["topics"]["t"]["partitions"].all? { |one| one["isr"].size == 3 } || now.call > give_up_at
  sleep 0.5
  @processes.close
  copies = (1..3).map { |id| (0..5).map { |i| Dir["#{@processes.dir}/#{id}/t-#{i}/*.log"].sort.map { |path| File.binread(path) }.join } }
  check "the three copies are the same, byte for byte (#{copies[0].sum(&:bytesize) / 1024} KB)", copies.uniq.size == 1
  check "enough happened to mean something", log.size > 20_000
ensure
  @processes.close("KILL")
  @failed || $! ? puts("files: #{@processes.dir}") : FileUtils.rm_rf(@processes.dir)
end
exit(@failed ? 1 : 0)
