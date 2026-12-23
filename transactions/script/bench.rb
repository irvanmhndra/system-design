# What a transfer between two shards costs.   ruby script/bench.rb   uses ports 8221 to 8224
#
# Each client moves money back and forth between its own two accounts, so nobody waits
# for anybody's lock: this measures the protocol, not the contention (the demo shows that).
require_relative "processes"

OPEN = Transactions::ACCOUNTS - Transactions::CLOSED
PAIRS = OPEN.each_slice(2).select { |pair| pair.size == 2 }

def measure(cluster, mode, clients, seconds: 3)
  times = Queue.new
  give_up_at = Transactions.now + seconds
  Array.new(clients) do |c|
    Thread.new do
      client = Transactions::Client.new(cluster.coordinator)
      a, b = PAIRS[c]
      n = 0
      while Transactions.now < give_up_at
        started = Transactions.now
        from, to = (n += 1).even? ? [ a, b ] : [ b, a ]
        status = client.transfer(mode, from, to, 1)["status"]
        times << [ Transactions.now - started, %w[committed done].include?(status) ]
      end
      client.close
    end
  end.each(&:join)
  list = Array.new(times.size) { times.pop }
  durations = list.map(&:first).sort
  [ list.size / seconds.to_f, durations[durations.size / 2] * 1000, list.count(&:last) * 100.0 / list.size ]
end

def row(text, (rate, ms, ok)) = puts("%-34s %10s %10.1f %8.0f%%" % [ text, rate.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse, ms, ok ])

raise "#{PAIRS.size} pairs, and each should be on two shards" unless PAIRS.all? { |a, b| Transactions.shard_of(a, 3) != Transactions.shard_of(b, 3) }

{ "with fsync" => {}, "without fsync" => { "TX_SYNC" => "0" } }.each do |name, env|
  cluster = Processes.new(8221, env:)
  begin
    cluster.start_all
    puts "\n%-34s %10s %10s %9s" % [ name, "per second", "median ms", "went in" ]
    [ 1, 4, PAIRS.size ].each do |clients|
      row("  two-phase commit, #{clients} client#{'s' if clients > 1}", measure(cluster, "2pc", clients))
      row("  saga, #{clients} client#{'s' if clients > 1}", measure(cluster, "saga", clients))
    end
  ensure
    cluster.close
    FileUtils.rm_rf(cluster.dir)
  end
end
