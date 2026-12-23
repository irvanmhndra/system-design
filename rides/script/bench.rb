# What durable workflows cost.   ruby script/bench.rb   uses port 8271
#
# 1. Replaying: the code runs from the top for every decision, so a decision costs more
#    the longer the history. Temporal's answer is continue-as-new: start a fresh run.
# 2. The engine: workflows of ten one-line activities (22 events each), with and
#    without fsync.
require_relative "processes"

def ms(seconds) = format("%.2f ms", seconds * 1000)

puts "replaying one decision"
loop_code = ->(w, input) { input["steps"].times { |i| w.activity("step", i) } }
[ 10, 100, 1000 ].each do |steps|
  history = [ { "type" => "started" } ]
  steps.times do |i|
    history << { "type" => "activity_scheduled", "seq" => i + 1, "name" => "step" }
    history << { "type" => "activity_completed", "seq" => i + 1, "result" => i }
  end
  runs = [ 2000 / steps, 5 ].max
  started = Rides.now
  runs.times { Rides::Runner.decide(loop_code, "x", { "steps" => steps + 1 }, history) }
  puts format("  %5d steps in the history: %s", steps, ms((Rides.now - started) / runs))
end

workflows = { "ten" => ->(w, _) { 10.times { |i| w.activity("step", i) } } }
{ "with fsync" => true, "without fsync" => false }.each do |name, sync|
  Dir.mktmpdir("rides-bench") do |dir|
    engine = Rides::EngineServer.new(dir, port: 8271, sync:)
    stop = false
    # As bin/worker does: some threads only decide, others only run activities, so a
    # thread waiting for one kind of work never holds up the other.
    poll = lambda do |kind, i|
      Thread.new do
        line = Rides::Line.new("127.0.0.1", 8271, timeout: 3)
        until stop
          if kind == :decide
            decision = line.call({ "api" => "take_decision", "worker" => "w#{i}" })
            next unless decision["id"]

            commands = Rides::Runner.decide(workflows["ten"], decision["id"], decision["input"], decision["history"])
            line.call({ "api" => "decide", "id" => decision["id"], "token" => decision["token"], "commands" => commands })
          else
            task = line.call({ "api" => "take_activity", "worker" => "w#{i}" })
            line.call({ "api" => "finish_activity", "id" => task["id"], "seq" => task["seq"], "token" => task["token"], "result" => task["args"][0] }) if task["id"]
          end
        end
        line.close
      end
    end
    workers = Array.new(4) { |i| poll.(:decide, i) } + Array.new(8) { |i| poll.(:act, i) }
    starter = Rides::Line.new("127.0.0.1", 8271)
    started = Rides.now
    200.times { |i| starter.call({ "api" => "start", "id" => "w#{i}", "type" => "ten", "input" => {} }) }
    sleep 0.05 until starter.call({ "api" => "overview" })["open"].zero? || Rides.now - started > 120
    took = Rides.now - started
    stop = true
    workers.each(&:join)
    puts format("engine %-14s 200 workflows of 10 activities in %.1f s: %d workflows, %d events a second", name, took, 200 / took, 200 * 22 / took)
    engine.close
  end
end
