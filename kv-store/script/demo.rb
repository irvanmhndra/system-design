# Runs a real cluster and makes its life hard:
#
#   ruby script/demo.rb
#
# Eight people keep adding items to shopping carts. Meanwhile two nodes are killed
# with `kill -9`, the network splits, and a sixth node joins. At the end, every item
# that was confirmed has to be there.
require "fileutils"
require "json"
require "net/http"

ROOT = File.expand_path("..", __dir__)
DATA = File.join(ROOT, "tmp/demo")
CARTS = 200
IDS = (1..5).map { |i| "n#{i}" }
@pids = {}
@errors = Hash.new(0)

def port(id) = 8120 + id.delete("n").to_i

def start(id, *options)
  options = [ "--cluster", IDS.map { |other| "#{other}=127.0.0.1:#{port(other) + 10}" }.join(",") ] if options.empty?
  @pids[id] = spawn({ "KV_CHAOS" => "1" }, "bin/node", id, "--port", port(id).to_s, "--peer-port", (port(id) + 10).to_s,
    "--data", File.join(DATA, id), *options, chdir: ROOT, out: File::NULL, err: [ File.join(DATA, "#{id}.log"), "a" ])
  wait_for("#{id} to start") { request("GET", id, "/cluster") }
end

def kill(id)
  Process.kill("KILL", @pids[id])
  Process.wait(@pids.delete(id))
end

# Connections are kept open. Thousands of short ones would use up all local ports.
def request(method, id, path, body = nil)
  connections = Thread.current[:connections] ||= {}
  http = connections[id] ||= Net::HTTP.start("127.0.0.1", port(id), open_timeout: 1, read_timeout: 5)
  response = http.send_request(method, path, body && JSON.generate(body))
  [ response.code.to_i, JSON.parse(response.body) ]
rescue SystemCallError, IOError, Timeout::Error => e
  connections.delete(id)
  @errors[[ id, e.class ]] += 1
  nil
end

def wait_for(what, seconds = 40)
  finish = Time.now + seconds
  until (result = yield)
    abort "FAILED: waited #{seconds} s for #{what}" if Time.now > finish
    sleep 0.1
  end
  result
end

def split(*groups) = groups.each { |group| group.each { |id| request("PUT", id, "/chaos", { blocked: groups.flatten - group }) } }
def say(text) = puts(format("%5.1f s  %s", Time.now - @began, text))

def keys_per_node(ids) = ids.to_h { |id| [ id, request("GET", id, "/cluster")&.last&.dig("stats", "keys") ] }

FileUtils.rm_rf(DATA)
FileUtils.mkdir_p(DATA)
abort "port 8121 is in use" if request("GET", "n1", "/cluster")
at_exit { @pids.each_value { |pid| Process.kill("TERM", pid) && Process.wait(pid) } }
@began = Time.now
IDS.map { |id| Thread.new { start(id) } }.each(&:join)
say "five nodes are running"

saved = Queue.new
durations = Queue.new
failed = Queue.new
siblings = Queue.new
stop = false
people = 8.times.map do |person|
  Thread.new do
    number = 0
    until stop
      id = IDS.sample
      path = "/kv/cart-#{rand(CARTS)}"
      item = "#{person}-#{number += 1}"
      started = Time.now
      status, found = request("GET", id, path)
      if [ 200, 404 ].include?(status)
        siblings << path if found["values"].size > 1
        # Several versions? For a cart, the right answer is all items of all of them.
        status, = request("PUT", id, path, { value: found["values"].flatten | [ item ], context: found["context"] })
      end
      status == 200 ? saved << [ path, item ] : failed << status
      durations << Time.now - started if status == 200
      sleep 0.01
    end
  end
end

sleep 3
kill("n2")
say "kill -9 n2"
sleep 3
kill("n4")
say "kill -9 n4: two of five are gone"
sleep 4
start("n2")
start("n4")
say "both are back"
sleep 3
split(%w[n1 n2], %w[n3 n4 n5])
say "the network is split: n1 n2 | n3 n4 n5"
sleep 5

wait_for("n1 to notice") { request("GET", "n1", "/cluster")&.last&.fetch("members", {})&.count { |_, member| member["alive"] } == 2 }
key = 100.times.map { |i| "city-#{i}" }.find { |name| (request("GET", "n1", "/owners/#{name}").last["owners"] & %w[n1 n2]).size == 1 }
left = request("PUT", "n1", "/kv/#{key}", { value: "written on the left" })
strict = request("PUT", "n1", "/kv/#{key}?strict=true", { value: "written on the left, strict" })
right = request("PUT", "n3", "/kv/#{key}", { value: "written on the right" })
strict_right = request("PUT", "n3", "/kv/#{key}-other?strict=true&w=1", { value: 1 })
say "same key on both sides: left #{left.first}, right #{right.first}"
say "strict on the left: #{strict.first} (#{strict.last['error']})"
abort "FAILED: the split didn't behave" unless [ left.first, right.first, strict.first ] == [ 200, 200, 503 ] && strict_right

split(IDS)
say "the network works again"
both = wait_for("both versions") { request("GET", "n5", "/kv/#{key}").then { |_, body| body if body && body["values"].size == 2 } }
say "reading it now gives both: #{both['values'].inspect}"

before = keys_per_node(IDS)
start("n6", "--join", "127.0.0.1:8131")
say "n6 joins"
wait_for("n6 to have its data") { request("GET", "n1", "/cluster").last["members"]["n6"]["status"] == "normal" }
say "n6 has copied its share and answers reads"
sleep 1
stop = true
people.each(&:join)
all = IDS + [ "n6" ]
expected = nil
wait_for("three copies of everything, and no more") do
  keys = keys_per_node(all).values
  total = Array.new(saved.size) { saved.pop.tap { |entry| saved << entry } }.map(&:first).uniq.size
  names = [ key ] + (request("GET", "n3", "/kv/#{key}-other").first == 200 ? [ "#{key}-other" ] : [])
  expected = 3 * (total + names.size)
  keys.none?(&:nil?) && (keys.sum - expected).between?(0, 3 * CARTS) && keys.sum % 3 == 0 && sleep(2) && keys_per_node(all).values == keys
end
say "keys per node before n6: #{before}"
say "keys per node now:       #{keys_per_node(all)}"

items = Array.new(saved.size) { saved.pop }
missing = items.group_by(&:first).sum do |path, list|
  _, found = request("GET", all.sample, "#{path}?strict=true&r=2")
  (list.map(&:last) - found["values"].flatten).size
end
times = Array.new(durations.size) { durations.pop }.sort
puts
puts "#{items.size} items confirmed, #{failed.size} attempts failed (#{Array.new(failed.size) { failed.pop || "node is dead" }.tally.map { |why, count| "#{why}: #{count}" }.join(", ")}), #{siblings.size} times someone merged two versions"
puts format("read + write: median %.0f ms, 99%% under %.0f ms", times[times.size / 2] * 1000, times[times.size * 99 / 100] * 1000)
logs = Dir["#{DATA}/*.log"].flat_map { |file| File.readlines(file) }
puts "connection errors: #{@errors.map { |(id, error), count| "#{id} #{error} #{count}x" }.join(', ')}"
puts "#{logs.size} lines in the error logs#{logs.any? ? ": #{logs.first(3).join}" : ''}"
abort "FAILED: #{missing} confirmed items are missing" if missing > 0
puts "OK: every confirmed item is there"
