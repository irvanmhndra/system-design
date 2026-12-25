# Three shops with their own /metrics, one server that watches them, and a phone that
# gets the alerts. The server is killed in the middle, a shop restarts (its counters
# begin at zero), and later one dies.
require "bundler/setup"
require "puma"
require "puma/server"
require "tmpdir"
require_relative "../lib/metrics"

DIR = Dir.mktmpdir
# A shop that sells: counts its requests and how long they took.
class Shop
  BOUNDS = [ 0.05, 0.1, 0.25, 0.5, 1, Float::INFINITY ].freeze
  attr_reader :total
  attr_accessor :slow, :closed

  def initialize
    @lock, @total, @slow = Mutex.new, 0, false
    restart
  end

  def restart = @lock.synchronize { @count, @buckets = 0, BOUNDS.to_h { [ it, 0 ] } }
  def sell
    return if closed

    took = rand * (slow ? 1.2 : 0.09)
    @lock.synchronize do
      @count += 1
      @total += 1
      BOUNDS.each { |bound| @buckets[bound] += 1 if took <= bound }
    end
  end

  def call(_)
    text = @lock.synchronize { Metrics::Text.line("sales_total", {}, @count) + @buckets.map { |bound, count| Metrics::Text.line("sale_seconds_bucket", { "le" => bound.infinite? ? "+Inf" : bound.to_s }, count) }.join }
    [ 200, {}, [ text ] ]
  end
end

serve = lambda do |app, port|
  Puma::Server.new(app).tap do |server|
    server.add_tcp_listener("127.0.0.1", port)
    server.run
  end
end
shops = (8381..8383).to_h { |port| [ port, Shop.new ] }
servers = shops.to_h { |port, shop| [ port, serve.(shop, port) ] }
phone = Queue.new
receiver = serve.(->(env) { phone << JSON.parse(env["rack.input"].read); [ 200, {}, [] ] }, 8380)

config = {
  directory: File.join(DIR, "data"), port: 8379, every: 1, block: 10, webhook: "http://127.0.0.1:8380/", timeout: 0.5,
  targets: shops.keys.map { |port| { job: "shop", host: "127.0.0.1", port: } },
  rules: [
    { name: "ShopDown", query: { metric: "up", window: 1 }, below: 1, for: 3 },
    { name: "Slow", query: { metric: "sale_seconds", quantile: 0.95, window: 5, by: [ "job" ] }, above: 0.5, for: 2 }
  ]
}
File.write(File.join(DIR, "config.json"), JSON.generate(config))
start = -> { spawn("bin/server", File.join(DIR, "config.json"), out: File::NULL, err: File::NULL) }
watcher = start.()
ask = ->(body) { JSON.parse(Net::HTTP.post(URI("http://127.0.0.1:8379/v1/query"), JSON.generate(body)).body) }
running = true
customers = shops.values.map { |shop| Thread.new { while running do shop.sell; sleep 0.005 end } }

sleep 8
Process.kill(:KILL, watcher)
Process.wait(watcher)
sleep 2
watcher = start.()
puts "killed the server that watches, back after 2 s"
sleep 4
shops[8382].restart
puts "shop 8382 restarted, its counters are at zero"
sleep 4
running = false
customers.each(&:join)
sleep 1.5
measured = ask.(metric: "sales_total", fn: "rate", window: 60, agg: "sum")[0]["value"]
running = true
customers = shops.values.map { |shop| Thread.new { while running do shop.sell; sleep 0.005 end } }
puts "#{phone.size} alerts so far"
shops.each_value { |shop| shop.slow = true }
puts "all shops are slow now"
sleep 9
shops.each_value { |shop| shop.slow = false }
shops[8383].closed = true
servers[8383].stop(true)
puts "fast again, but shop 8383 is dead"
sleep 11
running = false
customers.each(&:join)
Process.kill(:TERM, watcher)
Process.wait(watcher)

store = Metrics::Store.new(File.join(DIR, "data"), block: 10_000)
counted = store.read({ Metrics::Labels::NAME => "sales_total" }, 0, 10**15).values.sum { Metrics::Query.increase(it) }
sold = shops.values.sum(&:total)
times = store.read({ Metrics::Labels::NAME => "up", "instance" => "127.0.0.1:8381" }, 0, 10**15).values[0].map(&:first)
puts "#{store.stats[:blocks]} blocks; asked every second, the longest gap is #{times.each_cons(2).map { |a, b| b - a }.max / 1000} s"
puts "rate over everything, just after the restart: #{measured.round} a second"
puts "sold #{sold}, counted #{counted.round} (#{(100 * counted / sold).round(1)}%)"
messages = Array.new(phone.size) { phone.pop }
messages.each { |it| puts "  #{it["status"].ljust(8)} #{it["name"]} #{it["labels"].map { |label, value| "#{label}=#{value}" }.join(" ")}" }
checks = {
  "every alert was sent once" => messages.map { it.values_at("key", "status") }.uniq.size == messages.size,
  "slow: fired and over" => messages.select { it["name"] == "Slow" }.map { it["status"] } == %w[firing resolved],
  "dead shop: fired, only that one" => messages.select { it["name"] == "ShopDown" }.map { [ it["status"], it["labels"]["instance"] ] } == [ [ "firing", "127.0.0.1:8383" ] ]
}
checks.each { |name, ok| puts "#{ok ? "ok " : "BAD"} #{name}" }
[ receiver, *servers.values_at(8381, 8382) ].each { it.stop(true) }
FileUtils.rm_rf(DIR)
exit 1 unless checks.values.all?
