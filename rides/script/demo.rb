# Rides in three cities for half a minute while processes die: workers are killed and
# frozen, the engine, a shard and the wallet are killed, the wallet loses 30 % of its
# answers. Then the books: did every ride go to the driver its workflow names, was
# nobody on two at once, was every completed trip charged exactly once?
#
#   ruby script/demo.rb     uses ports 8261 to 8266
require_relative "processes"

RIDING = 30
cluster = Processes.new(8261, env: { "RIDES_LOSE" => "0.3" })
ok = true
check = lambda do |good, text|
  puts "#{good ? 'ok  ' : 'FAIL'} #{text}"
  ok &&= good
end

begin
  cluster.start_all
  phones = Rides::Phones.new(engine: Rides.address(cluster.address("engine")), shards: Rides.shard_addresses(cluster.shards), drivers: 25, riders: 2.0, seed: 7)
  started = Rides.now
  # The engine and the wallet keep their counters in memory, so they die first.
  plan = [
    [ 4, "kill -9 the wallet", -> { cluster.kill("wallet") } ],
    [ 7, "kill -9 the engine", -> { cluster.kill("engine") } ],
    [ 11, "kill -9 worker a", -> { cluster.kill("worker a") } ],
    [ 14, "freeze worker b for 4 s", -> { cluster.signal("worker b", "STOP") } ],
    [ 18, "thaw worker b", -> { cluster.signal("worker b", "CONT") } ],
    [ 20, "kill -9 shard jakarta-east", -> { cluster.kill("jakarta-east") } ],
    [ 24, "freeze shard bandung for 2 s", -> { cluster.signal("bandung", "STOP") } ],
    [ 26, "thaw shard bandung", -> { cluster.signal("bandung", "CONT") } ]
  ]
  plan.each do |at, text, action|
    sleep [ at - (Rides.now - started), 0 ].max
    puts format("%5.1f s  %s", Rides.now - started, text)
    action.()
  end
  sleep [ RIDING - (Rides.now - started), 0 ].max
  phones.stop_riders
  puts format("%5.1f s  riders stop asking; waiting for every trip to end", Rides.now - started)
  give_up_at = Rides.now + 90
  sleep 0.5 until (cluster.ask("engine", { "api" => "overview" })&.fetch("open") == 0 && phones.city.busy.zero?) || Rides.now > give_up_at
  phones.close

  flows = cluster.ask("engine", { "api" => "flows" }, timeout: 10)["flows"]
  overview = cluster.ask("engine", { "api" => "overview" })
  ledger = cluster.ask("wallet", { "api" => "ledger" })
  charges = cluster.ask("wallet", { "api" => "charges" }, timeout: 10)["charges"]
  results = flows.map { |flow| flow.dig("result", "status") }.tally
  completed = flows.select { |flow| flow.dig("result", "status") == "completed" }
  histories = completed.map { |flow| cluster.ask("engine", { "api" => "describe", "id" => flow["id"] }, timeout: 5)["history"] }
  waits = histories.map { |history| history.find { |event| event["type"] == "activity_completed" && history.any? { |e| e["type"] == "activity_scheduled" && e["seq"] == event["seq"] && e["name"] == "assign" } }["at"] - history.first["at"] }.sort
  both = histories.count { |history| history.any? { |event| event["type"] == "activity_completed" && event["result"].is_a?(Hash) && event["result"]["asked"] == 2 } }

  puts
  puts "#{flows.size} trips: #{completed.size} completed, #{results.fetch('no_driver', 0)} without a driver, #{results.fetch('driver_lost', 0)} lost, #{results.fetch('failed', 0)} failed"
  puts "     a driver took a median #{waits[waits.size / 2].round(1)} s to get (#{waits[(waits.size * 0.9).floor].round(1)} s for 9 in 10)" if waits.any?
  puts "     #{both} completed trips asked both Jakarta shards; drivers crossed a shard line #{phones.city.crossings} times"
  puts "     leases that ran out: #{overview['expired']['decisions']} decisions, #{overview['expired']['activities']} activities"
  puts "     the wallet was asked again for #{ledger['asked_again']} charges whose answers it had lost, and took none twice"
  problems = Rides::Check.problems(flows, phones.city.rides, charges)
  check.(problems.empty?, problems.empty? ? "#{phones.city.rides.size} rides, #{charges.size} charges: every ride by the driver its workflow names, nobody on two at once, every completed trip charged once" : problems.first(10).join("\n     "))
  check.(flows.none? { |flow| flow["problem"] }, "no workflow stuck on a decision it can't make")
  check.(overview["open"].zero?, "every trip ended")
  check.(completed.size >= flows.size * 0.6, "most trips found a driver")
  check.(overview["expired"]["decisions"] + overview["expired"]["activities"] > 0, "work held by the frozen worker went to another")
  check.(ledger["asked_again"].positive?, "charges whose answer got lost were asked again")
ensure
  cluster.close
  puts "files: #{cluster.dir}" unless ok
  FileUtils.rm_rf(cluster.dir) if ok
end
exit(ok ? 0 : 1)
