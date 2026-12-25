# Three id servers with leases, against three with a number from a config file.
# In the middle: one is killed, one is frozen until somebody else has its number.
require "bundler/setup"
require "net/http"
require_relative "../lib/ids"

URL = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/ids_test")
raise "the demo empties the database: use one that ends in _test" unless URL.end_with?("_test")

db = PG.connect(URL)
db.exec("SET client_min_messages = warning; DROP TABLE IF EXISTS workers, blocks")
# Only three numbers and a short lease, so that they really are used again.
start = lambda do |port|
  pid = spawn({ "DATABASE_URL" => URL, "PORT" => port.to_s, "WORKERS" => "3", "TTL" => "1500" }, "bin/server", out: File::NULL)
  50.times do
    TCPSocket.new("127.0.0.1", port).close
    break
  rescue SystemCallError
    sleep 0.1
  end
  pid
end
ports = [ 8331, 8332, 8333, 8334 ]
servers = ports.first(3).to_h { |port| [ port, start.(port) ] }

ids, refused, failed = Queue.new, Queue.new, Queue.new
running = true
clients = ports.flat_map { |port| [ port ] * 3 }.map do |port|
  Thread.new do
    while running
      begin
        Net::HTTP.start("127.0.0.1", port, read_timeout: 1, max_retries: 0) do |http|
          while running
            answer = http.post("/v1/ids?count=100", "")
            answer.code == "200" ? JSON.parse(answer.body)["ids"].each { |id| ids << id.to_i } : (refused << answer.body; sleep 0.02)
          end
        end
      rescue SystemCallError, IOError, Timeout::Error
        failed << port
        sleep 0.05
      end
    end
  end
end

sleep 2
Process.kill(:KILL, servers[8331])
Process.wait(servers[8331])
puts "killed one server"
sleep 0.5
Process.kill(:STOP, servers[8332])
puts "froze another"
sleep 2.5
servers[8334] = start.(8334)
servers[8331] = start.(8331)
holders = db.exec("SELECT id, epoch FROM workers ORDER BY id").map { |row| "#{row["id"]}: #{row["epoch"]}x" }
puts "started two; how often each number was given out: #{holders.join(", ")}"
sleep 1
Process.kill(:CONT, servers[8332])
puts "the frozen one goes on"
sleep 3
running = false
clients.each(&:join)
servers.each_value { |pid| Process.kill(:TERM, pid) }
servers.each_value { |pid| Process.wait(pid) }

all = Array.new(ids.size) { ids.pop }
puts "#{all.size} ids, #{refused.size} answers 503, #{failed.size} requests failed"
reasons = Array.new(refused.size) { JSON.parse(refused.pop)["error"].gsub(/\d+/, "N") }.tally
reasons.each { |reason, count| puts "  #{count}x #{reason}" }
puts "#{all.uniq.size == all.size ? "ok " : "BAD"} no id was given out twice"

# The same number twice, from two copies of one config file.
wide = [ 0, Ids::Layout::LAST_TIME ]
copies = Array.new(2) { Ids::Snowflake.new(7, window: wide) }
both = copies.map { |copy| Thread.new { Array.new(200) { sleep 0.0005; copy.next_id } } }.flat_map(&:value)
puts "with a copied config file: #{both.size - both.uniq.size} duplicates among #{both.size} ids"
exit 1 unless all.uniq.size == all.size
