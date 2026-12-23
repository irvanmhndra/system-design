# A bad day, and the books still have to be right:
#
#   ruby script/demo.rb
#
# Starts the API, two workers and the fake provider on a throwaway database
# (payments_demo). For 25 seconds customers pay, merchants refund and pay out,
# while a tenth of all provider calls go wrong, clients lose patience and ask
# again, and the API and the workers are killed. At the end the provider's own
# books are compared with ours: nobody was charged twice, nothing is missing.
require "etc"
require "json"
require "net/http"
require "securerandom"
require "fileutils"
require "socket"
require "openssl"

ROOT = File.expand_path("..", __dir__)
API, PROVIDER = 8118, 8119
LOGS = File.join(ROOT, "tmp/demo")
CUSTOMERS = 10
SECONDS = 25
ENV.update(
  "RAILS_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1", "ADMIN_TOKEN" => SecureRandom.hex(16), "RAILS_LOG_LEVEL" => "warn",
  "DATABASE_URL" => ENV.fetch("DEMO_DATABASE_URL", "postgresql://#{Etc.getpwuid.name}@127.0.0.1/payments_demo"),
  "PROVIDER_SECRET" => SecureRandom.hex(16), "PROVIDER_URL" => "http://127.0.0.1:#{PROVIDER}", "PROVIDER_PORT" => PROVIDER.to_s,
  "PROVIDER_WEBHOOK_URL" => "http://127.0.0.1:#{API}/v1/provider/webhooks", "CHAOS" => "0.1", "HANG" => "1", "REPORT_SECONDS" => "0",
  "PROVIDER_TIMEOUT" => "0.5", "LEASE_SECONDS" => "3", "RETRY_SECONDS" => "0.3", "HOLD_SECONDS" => "3", "SETTLEMENT_SECONDS" => "1", "SETTLEMENT_GRACE" => "1",
  "WEBHOOK_RETRY_SECONDS" => "0.5", "WEBHOOK_TIMEOUT" => "1", "ALLOW_PRIVATE_WEBHOOKS" => "1", "DB_POOL" => "20"
)
FileUtils.mkdir_p(LOGS)
FileUtils.rm_f(Dir.glob(File.join(LOGS, "*")))
$t0 = Time.now
$children = {}
$failures = []
at_exit do
  $children.each_value do |pid|
    Process.kill("KILL", -pid)
    Process.wait(pid)
  rescue StandardError
    nil
  end
end

def say(message) = puts(format("%5.1fs  %s", Time.now - $t0, message))
def check(name, ok, detail = nil) = (say("#{ok ? 'ok  ' : 'FAIL'} #{name}#{" (#{detail})" if detail}") || ($failures << name unless ok))

def start(name, *command)
  log = File.join(LOGS, "#{name}.log")
  $children[name] = Process.spawn(*command, chdir: ROOT, out: [ log, "a" ], err: [ log, "a" ], pgroup: true)
end

def kill(name)
  Process.kill("KILL", -$children.fetch(name))
  Process.wait($children.delete(name))
end

def start_api = start("api", "bin/rails", "server", "-p", API.to_s, "--pid", File.join(LOGS, "api-#{SecureRandom.hex(4)}.pid"))

def http(verb, port, path, body = nil, token:, key: nil, patience: 10)
  request = Net::HTTP.const_get(verb.capitalize).new(path, { "Content-Type" => "application/json", "Authorization" => "Bearer #{token}", "Idempotency-Key" => key }.compact)
  request.body = JSON.generate(body) if body
  response = Net::HTTP.start("127.0.0.1", port, open_timeout: patience, read_timeout: patience, max_retries: 0) { |connection| connection.request(request) }
  [ response.code.to_i, response.body.to_s.empty? ? nil : JSON.parse(response.body) ]
end

def admin(path) = http(:get, API, "/v1/admin/#{path}", token: ENV["ADMIN_TOKEN"]).last
def provider(verb, path, body = nil) = http(verb, PROVIDER, path, body, token: ENV["PROVIDER_SECRET"]).last

def wait(limit, what)
  started = Time.now
  until yield
    abort "gave up waiting for #{what}; see tmp/demo/*.log" if Time.now - started > limit
    sleep 0.1
  end
  (Time.now - started).round(1)
end

# What a careful client does: one key, and again with it until there is an answer.
# It is impatient, so it often asks again while the first request is still running.
$repeats = Queue.new
def insist(random, path, body, token)
  key = SecureRandom.uuid
  loop do
    status, answer = http(:post, API, path, body, token:, key:, patience: random.rand < 0.1 ? 0.02 : 5)
    return [ status, answer ] if status < 500
    raise "HTTP #{status}: #{answer}" if status == 500
    $repeats << 1
    sleep 0.1
  rescue SystemCallError, IOError, Timeout::Error, Net::HTTPBadResponse
    $repeats << 1
    sleep 0.1
  end
end

# A merchant's server for webhooks. It fails now and then.
$received = {}
def merchant_server
  server = TCPServer.new("127.0.0.1", 0)
  random = Random.new(7)
  Thread.new do
    loop do
      Thread.new(server.accept) do |socket|
        length = 0
        while (line = socket.gets) && line != "\r\n"
          length = line[/\Acontent-length: (\d+)/i, 1].to_i if line.match?(/\Acontent-length/i)
        end
        event = JSON.parse(socket.read(length))
        bad = random.rand < 0.1
        $received[event["id"]] = event unless bad
        socket.write("HTTP/1.1 #{bad ? '500 No' : '200 OK'}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      rescue StandardError
        nil
      ensure
        socket.close
      end
    end
  end
  "http://127.0.0.1:#{server.addr[1]}/hooks"
end

say "Preparing payments_demo..."
system({ "DISABLE_DATABASE_ENVIRONMENT_CHECK" => "1" }, "bin/rails", "db:create", "db:migrate", "payments:reset", chdir: ROOT, exception: true, out: File::NULL)
start("provider", "bin/provider")
start_api
2.times { |i| start("worker#{i}", "bin/worker") }
wait(30, "the API") { http(:get, API, "/v1/admin/audit", token: ENV["ADMIN_TOKEN"]).first == 200 rescue false }
hooks = merchant_server
shops = Array.new(3) { |i| http(:post, API, "/v1/merchants", { name: "Shop #{i}", webhook_url: hooks }, token: "x").last["api_key"] }

say "1. #{CUSTOMERS} customers pay for #{SECONDS} seconds; one in ten provider calls goes wrong"
wanted = Queue.new # [shop, payment id, amount]
finish = Time.now + SECONDS
customers = Array.new(CUSTOMERS) do |i|
  Thread.new do
    random = Random.new(i)
    while Time.now < finish
      shop = shops.sample(random:)
      amount = random.rand(100..50_000)
      declined = random.rand < 0.1
      later = random.rand < 0.2
      status, payment = insist(random, "/v1/payments", { amount:, currency: "USD", source: declined ? "tok_declined" : "tok_ok", capture: !later }, shop)
      raise "payment: #{status} #{payment}" unless [ 201, 202 ].include?(status)

      wanted << [ shop, payment["id"], amount ]
      id = payment["id"]
      insist(random, "/v1/payments/#{id}/#{random.rand < 0.8 ? 'capture' : 'void'}", {}, shop) if payment["status"] == "authorized"
      # Refunds of a half or all, twice at the same time now and then.
      if payment["status"] == "captured" && random.rand < 0.25
        Array.new(random.rand(1..2)) { |n| Thread.new { insist(Random.new(n), "/v1/payments/#{id}/refunds", random.rand < 0.5 ? {} : { amount: (amount / 2.0).ceil }, shop) } }.each(&:join)
      end
    end
  end
end
payouts = Thread.new do
  random = Random.new(99)
  while Time.now < finish
    shops.each do |shop|
      available = (http(:get, API, "/v1/balance", token: shop).last["balances"].first || {}).fetch("available", 0)
      # Twice at the same time, each for everything.
      Array.new(2) { Thread.new { insist(random, "/v1/payouts", { amount: available, currency: "USD" }, shop) } }.each(&:join) if available.positive?
    rescue SystemCallError, IOError, Timeout::Error
      nil
    end
    sleep 1
  end
end

chaos = [
  [ 4, "Kill the API", -> { kill("api") && start_api } ],
  [ 8, "Kill a worker", -> { kill("worker0") && start("worker0", "bin/worker") } ],
  [ 12, "Freeze the other worker for 5 seconds", -> { Process.kill("STOP", -$children["worker1"]) } ],
  [ 17, "It wakes up, and goes on with what others have finished", -> { Process.kill("CONT", -$children["worker1"]) } ],
  [ 20, "Kill the API and both workers", -> { %w[api worker0 worker1].each { |name| kill(name) } && start_api && 2.times { |i| start("worker#{i}", "bin/worker") } } ]
]
began = Time.now
chaos.each do |at, what, action|
  sleep [ began + at - Time.now, 0 ].max
  say "     #{what}"
  action.call
end
(customers + [ payouts ]).each(&:join)

say "2. Quiet. The workers finish what was left open"
say "     nothing is pending after #{wait(40, 'open operations') { admin('audit')['pending_operations'].zero? rescue false }} s"
sleep 1.2 # so that everything is older than SETTLEMENT_GRACE
say "3. The provider sends its report, with five mistakes in it"
report = provider(:post, "/v1/settlements", { faults: %w[missing wrong_amount unknown twice wrong_total] })
wait(40, "the import") { admin("audit")["accounts"].none? { |a| a["kind"] == "provider_receivable" && a["balance"] > 1_000_000 } && admin("discrepancies")["discrepancies"].size >= 5 }
sleep 1

say "Results"
def all(kind, shop)
  list = []
  loop do
    page = http(:get, API, "/v1/#{kind}?limit=100#{"&before=#{list.last['id']}" if list.any?}", token: shop).last[kind]
    return list if page.empty?

    list += page
  end
end
wait(40, "the webhooks") { shops.all? { |shop| http(:get, API, "/v1/events?limit=100", token: shop).last["events"].none? { |e| e["delivery"] == "pending" } } }
payments = shops.flat_map { |shop| all("payments", shop) }
paid_out = shops.flat_map { |shop| all("payouts", shop) }.select { |p| p["status"] == "succeeded" }
events = shops.flat_map { |shop| all("events", shop) }
theirs = provider(:get, "/v1/operations")["operations"].select { |op| op["status"] == "succeeded" }
took = theirs.select { |op| %w[charge capture].include?(op["kind"]) }
gave = theirs.select { |op| op["kind"] == "refund" }
sum = ->(list, key = "amount") { list.sum { |x| x[key] } }
captured = payments.select { |p| p["status"] == "captured" }

say "     #{payments.size} payments, #{gave.size} refunds, #{paid_out.size} payouts; clients asked again #{$repeats.size} times"
check "one payment for everything a customer wanted", payments.map { |p| p["id"] }.sort == Array.new(wanted.size) { wanted.pop[1] }.sort
check "the provider took money exactly as often as we say", took.size == captured.size && sum[took] == sum[captured, "captured_amount"], "#{took.size} times, #{sum[took]}"
check "and gave back exactly as much", sum[gave] == sum[payments, "refunded_amount"], sum[gave].to_s
bank_out = theirs.select { |op| op["kind"] == "payout" }
check "payouts agree, and no merchant was paid twice", bank_out.size == paid_out.size && sum[bank_out] == sum[paid_out], sum[paid_out].to_s
check "nothing is undecided", payments.none? { |p| p["status"] == "processing" || p["pending_operation"] }
audit = admin("audit")
check "the books add up", audit["ok"], audit["problems"].first(3).join("; ")
bank = audit["accounts"].find { |a| a["kind"] == "bank" }["balance"]
check "our bank account has what arrived, less what we paid out", bank == report["lines"].sum { |l| l["amount"] - l["fee"] } - sum[paid_out], bank.to_s
found = admin("discrepancies")["discrepancies"]
check "all five mistakes in the report were found, and nothing else", found.map { |d| d["kind"] }.sort == %w[missing settled_twice unknown_line wrong_amount wrong_total], found.map { |d| d["kind"] }.tally.inspect
check "every webhook arrived", events.all? { |e| $received.key?(e["id"]) }, "#{events.size} events"
newest = $received.values.select { |e| e["type"].start_with?("payment.") }.group_by { |e| e["data"]["id"] }.transform_values { |list| list.max_by { |e| e["data"]["version"] }["data"]["status"] }
check "and the newest one says how the payment ended", payments.all? { |p| newest[p["id"]] == p["status"] }

puts
puts $failures.empty? ? "All checks passed." : "FAILED: #{$failures.join(', ')}"
exit($failures.empty? ? 0 : 1)
