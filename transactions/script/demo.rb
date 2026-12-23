# Clients move money between accounts on three shards while the coordinator dies at the
# worst moments and shards crash or freeze. First with two-phase commit, then with sagas.
# Then the books: what each shard really did, against what the clients were told.
#
#   ruby script/demo.rb          uses ports 8211 to 8214
require_relative "processes"

CLIENTS = 8
$stdout.sync = true
@failed = false
@cluster = Processes.new(8211)

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

def median(list) = list.sort[list.size / 2] || 0

def phase(mode, seconds, faults, transfers)
  began = Transactions.now
  said = ->(text) { puts "  %4.1f s: %s" % [ Transactions.now - began, text ] }
  stop = false
  times = Queue.new
  clients = Array.new(CLIENTS) do |c|
    Thread.new do
      client = Transactions::Client.new(@cluster.coordinator, timeout: 8)
      random = Random.new(c + mode.size)
      n = 0
      until stop
        from, to = Transactions::ACCOUNTS.sample(2, random:)
        id = "#{mode}-#{c}-#{n += 1}"
        amount = random.rand(1..300)
        transfers[id] = { mode:, from:, to:, amount:, said: "unknown" }
        started = Transactions.now
        begin
          answer = client.transfer(mode, from, to, amount, id:)
          transfers[id][:said] = answer["status"]
          transfers[id][:reason] = answer["reason"]&.gsub(/A\d\d/, "an account")
          times << Transactions.now - started
        rescue Transactions::Client::Unknown
          nil
        end
      end
      client.close
    end
  end
  # Audits: every account at one moment.
  sums = []
  auditor = Thread.new do
    client = Transactions::Client.new(@cluster.coordinator, timeout: 2)
    until stop
      result = client.audit rescue nil
      sums << result["sum"] if result && result["status"] == "read"
      sleep 0.1
    end
    client.close
  end
  # While the coordinator is down: how many accounts stay locked?
  held = 0
  watcher = Thread.new do
    until stop
      held = [ held, (0..2).sum { |i| @cluster.ask(i, { "api" => "status" })&.fetch("locks")&.size.to_i } ].max unless @cluster.up?(:coordinator)
      sleep 0.1
    end
  end

  faults.each do |second, fault, *args|
    sleep [ began + second - Transactions.now, 0 ].max
    case fault
    when :failpoint
      @cluster.ask(:coordinator, { "api" => "failpoint", "at" => args[0] })
      said.("the coordinator will die #{args[1]}")
    when :kill
      @cluster.kill(args[0])
      said.("shard #{args[0]} killed; it starts again 1.5 s later")
    when :freeze
      @cluster.signal(args[0], "STOP")
      sleep 1
      @cluster.signal(args[0], "CONT")
      said.("shard #{args[0]} was frozen for a second")
    end
  end
  sleep [ began + seconds - Transactions.now, 0 ].max
  stop = true
  [ *clients, auditor, watcher ].each(&:join)
  [ Array.new(times.size) { times.pop }, sums, held ]
end

begin
  @cluster.start_all
  transfers = {}
  puts "#{CLIENTS} clients, 30 accounts on 3 shards\n\nTwo-phase commit, 12 seconds"
  times, sums, held = phase("2pc", 12, [
    [ 1.5, :failpoint, "after_votes", "after the votes, before deciding" ],
    [ 4.5, :failpoint, "after_decision", "right after writing the decision" ],
    [ 7, :failpoint, "mid_commit", "between telling the two shards" ],
    [ 9, :kill, 1 ], [ 10.5, :freeze, 2 ]
  ], transfers)
  tally = transfers.values.map { |transfer| transfer[:said] }.tally
  puts "#{tally['committed'].to_i} committed, #{tally['aborted'].to_i} aborted, #{tally['unknown'].to_i} without an answer; a transfer took #{(median(times) * 1000).round(1)} ms (median)"
  reasons = transfers.values.filter_map { |transfer| transfer[:reason] if transfer[:said] == "aborted" }.tally.sort_by { |_, n| -n }
  puts "     aborted because: #{reasons.first(4).map { |reason, n| "#{reason} (#{n})" }.join('; ')}"
  check "#{sums.size} audits, every one saw exactly #{Transactions::TOTAL}", sums.any? && sums.uniq == [ Transactions::TOTAL ]
  puts "     while the coordinator was down, up to #{held} accounts stayed locked, waiting for it"

  puts "\nSagas, 10 seconds"
  before = transfers.size
  times, sums, = phase("saga", 10, [
    [ 1.5, :failpoint, "saga_after_debit", "in a saga, after the debit" ],
    [ 4, :kill, 0 ], [ 7, :freeze, 1 ]
  ], transfers)
  tally = transfers.values.last(transfers.size - before).map { |transfer| transfer[:said] }.tally
  puts "#{tally['done'].to_i} done, #{tally['compensated'].to_i} given back, #{tally['failed'].to_i} failed, #{tally['unknown'].to_i} without an answer; a transfer took #{(median(times) * 1000).round(1)} ms (median)"
  missing = sums.reject { |sum| sum == Transactions::TOTAL }
  check "#{missing.size} of #{sums.size} audits saw money in the middle of a saga (up to #{Transactions::TOTAL - (missing.min || Transactions::TOTAL)} missing), as expected", missing.any?

  give_up_at = Transactions.now + 15
  sleep 0.2 until (statuses = (0..2).map { |i| @cluster.ask(i, { "api" => "status" }) }).all? { |status| status && status["prepared"].empty? } &&
                  (overview = @cluster.ask(:coordinator, { "api" => "overview" })) && overview.values_at("running", "sagas", "pending").all?(&:empty?) || Transactions.now > give_up_at
  ledger = (0..2).flat_map { |i| @cluster.ask(i, { "api" => "ledger" })["ledger"] }
  balances = statuses.map { |status| status["balances"] }.reduce(:merge)
  problems = Transactions::Books.problems(transfers, ledger, balances)
  check "#{transfers.size} transfers, #{ledger.size} movements: every one whole or not at all, nothing twice, #{number = balances.values.sum} in all", problems.empty?
  problems.first(10).each { |problem| puts "     #{problem}" }
  check "nothing locked and nothing half done at the end", statuses.all? { |status| status["locks"].empty? }
  check "enough happened to mean something", transfers.size > 1000
ensure
  @cluster.close
  @failed || $! ? puts("files: #{@cluster.dir}") : FileUtils.rm_rf(@cluster.dir)
end
exit(@failed ? 1 : 0)
