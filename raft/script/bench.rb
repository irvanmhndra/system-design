# What a write costs, and what makes it cheaper.   ruby script/bench.rb   uses ports 8191 to 8195
require_relative "processes"

def measure(addresses, clients, seconds: 2)
  times = Queue.new
  give_up_at = Raft.now + seconds
  Array.new(clients) do |c|
    Thread.new do
      client = Raft::Client.new(addresses)
      while Raft.now < give_up_at
        started = Raft.now
        yield client, c
        times << Raft.now - started
      end
      client.close
    end
  end.each(&:join)
  list = Array.new(times.size) { times.pop }.sort
  [ list.size / seconds.to_f, list[list.size / 2] * 1000 ]
end

def row(text, (rate, ms)) = puts("%-44s %10s %10.1f" % [ text, rate.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse, ms ])

{ "three nodes" => [ 3, {} ], "three nodes, without fsync" => [ 3, { "RAFT_SYNC" => "0" } ], "five nodes" => [ 5, {} ] }.each do |name, (size, env)|
  cluster = Processes.new(8191, size:, env:)
  begin
    cluster.start_all
    puts "\n%-44s %10s %10s" % [ name, "per second", "median ms" ]
    [ 1, 8, 64 ].each { |clients| row("  writes, #{clients} client#{'s' if clients > 1}", measure(cluster.addresses, clients) { |client, c| client.put("k#{c}", "v") }) }
    row("  reads, asking the others, 8 clients", measure(cluster.addresses, 8) { |client, c| client.get("k#{c}") }) if env.empty?
  ensure
    cluster.close("KILL")
    FileUtils.rm_rf(cluster.dir)
  end
end
