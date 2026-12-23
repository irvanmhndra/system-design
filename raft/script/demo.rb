# Clients read, write and compare-and-set a few keys, while nodes are killed, frozen
# and cut off. Then every key's history is checked: could it have happened one
# operation at a time, each between its call and its answer?
#
#   ruby script/demo.rb              uses ports 8181 to 8185
#   ruby script/demo.rb --unsafe     the leader answers reads alone, and never asks whether it still leads
require_relative "processes"

UNSAFE = ARGV.include?("--unsafe")
SECONDS = UNSAFE ? 12 : 20
CLIENTS = 8
KEYS = 12
$stdout.sync = true
@failed = false
@cluster = Processes.new(8181, env: UNSAFE ? { "RAFT_READS" => "local", "RAFT_CHECK_QUORUM" => "0" } : {})
now = -> { Raft.now }

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

def median(list) = list.sort[list.size / 2] || 0

begin
  @cluster.start_all
  began = now.call
  said = ->(text) { puts "  %4.1f s: %s" % [ now.call - began, text ] }
  at = ->(second) { sleep [ began + second - now.call, 0 ].max }
  leader = lambda do
    give_up_at = now.call + 10
    sleep 0.05 until (found = @cluster.leader) || now.call > give_up_at
    found
  end
  puts "#{CLIENTS} clients (two of them only read), 5 nodes, #{SECONDS} seconds#{' (reads answered by the leader alone)' if UNSAFE}"

  history = Queue.new
  clients = Array.new(CLIENTS) do |c|
    Thread.new do
      client = Raft::Client.new(@cluster.addresses, timeout: 6)
      random = Random.new(c)
      seen = {}
      n = 0
      while now.call - began < SECONDS
        key = "k#{random.rand(KEYS)}"
        # Two only read, like a dashboard: they stay with whoever answers them.
        kind = c < 2 ? :read : %i[read read write cas].sample(random:)
        call = now.call
        op = begin
          case kind
          when :read
            seen[key] = client.get(key)
            Raft::Checker::Op.new(:read, nil, nil, seen[key], call, now.call)
          when :write
            value = "#{c}-#{n += 1}"
            client.put(key, value)
            seen[key] = value
            Raft::Checker::Op.new(:write, value, nil, nil, call, now.call)
          when :cas
            value = "#{c}-#{n += 1}"
            result = client.cas(key, seen[key], value)
            op = Raft::Checker::Op.new(:cas, value, seen[key], result["ok"], call, now.call, result["value"])
            seen[key] = result["ok"] ? value : result["value"]
            op
          end
        rescue Raft::Client::Unknown
          # A read that failed did nothing. A write may have happened, or may still.
          Raft::Checker::Op.new(kind, value, seen[key], nil, call, nil) unless kind == :read
        end
        history << [ key, op ] if op
        sleep random.rand * 0.004
      end
      client.close
    end
  end

  faults = UNSAFE ? [ [ 3, :cut ], [ 8, :heal ] ] : [ [ 2, :kill_leader ], [ 4, :restart ], [ 5.5, :cut ], [ 8.5, :heal ], [ 10, :freeze ], [ 12, :thaw ], [ 13.5, :kill_two ], [ 15, :restart ], [ 16.5, :kill_three ], [ 18, :restart ] ]
  victims = []
  faults.each do |second, fault|
    at.(second)
    case fault
    when :kill_leader
      victims = [ leader.() ]
      @cluster.stop(victims[0], "KILL")
      said.("node #{victims[0]}, the leader, killed")
    when :restart
      victims.each { |id| @cluster.start(id) }
      said.("node#{'s' if victims.size > 1} #{victims.join(', ')} started again")
    when :cut
      victims = [ leader.() ]
      @cluster.isolate(victims)
      said.("node #{victims[0]}, the leader, cut off from the others")
    when :heal
      @cluster.heal
      said.("the network heals")
    when :freeze
      victims = [ leader.() ]
      @cluster.signal(victims[0], "STOP")
      said.("node #{victims[0]}, the leader, frozen. It will wake up and think it still leads")
    when :thaw
      @cluster.signal(victims[0], "CONT")
      said.("node #{victims[0]} goes on")
    when :kill_two, :kill_three
      victims = (@cluster.ids - [ leader.() ]).sample(2) + (fault == :kill_three ? [ leader.() ] : [])
      victims.each { |id| @cluster.stop(id, "KILL") }
      said.("nodes #{victims.join(', ')} killed#{fault == :kill_three ? ': only two are left, too few to decide anything' : ''}")
    end
  end
  clients.each(&:join)

  # The last word on every key, after everything healed.
  last = Raft::Client.new(@cluster.addresses, timeout: 10)
  KEYS.times do |i|
    call = now.call
    history << [ "k#{i}", Raft::Checker::Op.new(:read, nil, nil, last.get("k#{i}"), call, now.call) ]
  end
  last.close

  ops = Array.new(history.size) { history.pop }
  done = ops.map(&:last).select(&:ret)
  writes = done.reject { |op| op.kind == :read }
  reads = done.select { |op| op.kind == :read }
  gaps = done.map(&:ret).sort.each_cons(2).map { |a, b| b - a }
  statuses = @cluster.statuses
  puts "#{done.size} operations answered, #{ops.size - done.size} without an answer; terms up to #{statuses.map { |one| one['term'] }.max}"
  puts "a write took #{(median(writes.map { |op| op.ret - op.call }) * 1000).round(1)} ms, a read #{(median(reads.map { |op| op.ret - op.call }) * 1000).round(1)} ms (median); the longest time without any answer was #{gaps.max&.round(1)} s"

  started = now.call
  wrong = ops.group_by(&:first).reject { |_, list| Raft::Checker.linearizable?(list.map(&:last)) }.keys
  checked = "#{(now.call - started).round(1)} s to check"
  if UNSAFE
    check "stale reads found on #{wrong.size} of #{KEYS} keys, as expected (#{checked})", wrong.any?
  else
    check "every key behaved like one register (#{checked})", wrong.empty?
    puts "     not: #{wrong.join(', ')}" if wrong.any?
    give_up_at = now.call + 10
    sleep 0.2 until (statuses = @cluster.statuses).size == 5 && statuses.map { |one| one.values_at("applied", "digest") }.uniq.size == 1 || now.call > give_up_at
    check "all five nodes are at #{statuses.map { |one| one['applied'] }.max} with the same data", statuses.size == 5 && statuses.map { |one| one.values_at("applied", "digest") }.uniq.size == 1
    check "enough happened to mean something", done.size > 3000
  end
ensure
  @cluster.close("KILL")
  @failed || $! ? puts("files: #{@cluster.dir}") : FileUtils.rm_rf(@cluster.dir)
end
exit(@failed ? 1 : 0)
