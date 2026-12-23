# Several API processes, one Redis, too many clients. Counts what gets through,
# then takes Redis away in both ways: gone, and there but silent.
#
#   ruby script/demo.rb        needs redis-server; uses ports 8121 to 8125
require "net/http"
require "json"
require "tmpdir"
require "securerandom"

ROOT = File.expand_path("..", __dir__)
REDIS = 8125
API = [ 8121, 8122, 8123 ].freeze
DIR = Dir.mktmpdir("rate-limiter")
@pids = {}
@failed = false

RULES = <<~YAML
  rules:
    - { name: exact, for: demo#sliding_log, by: caller, algorithm: sliding_log, limit: 500, per: 1h }
    - { name: rate, for: demo#token_bucket, by: caller, algorithm: token_bucket, limit: 200, per: 1s, burst: 100 }
    - { name: leased, for: demo#sliding_window, by: caller, algorithm: token_bucket, limit: 3000, per: 1h, lease: 20 }
    - { name: open, for: demo#fixed_window, by: caller, algorithm: fixed_window, limit: 5, per: 1h, without_redis: allow }
    - { name: share, for: demo#search, by: caller, algorithm: token_bucket, limit: 300, per: 1h, without_redis: local }
    - { name: closed, for: demo#login, by: ip, algorithm: sliding_window, limit: 100000, per: 1h, without_redis: deny }
YAML

def run(name, env, *command)
  @pids[name] = Process.spawn(env, *command, chdir: ROOT, out: File.join(DIR, "#{name}.log"), err: [ :child, :out ])
end

def redis_up
  run(:redis, {}, "redis-server", "--port", REDIS.to_s, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", DIR)
end

def stop(name, signal = "TERM")
  pid = @pids.delete(name) or return
  Process.kill("CONT", pid)
  Process.kill(signal, pid)
  Process.wait(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def wait_for(port, seconds: 30)
  deadline = now + seconds
  until (Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up")).code == "200" rescue false)
    abort "port #{port} doesn't answer, see #{DIR}" if now > deadline
    sleep 0.1
  end
end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

# clients threads, each with its own connection, spread over the API processes.
# Returns [status, seconds] of every request.
def load(path, clients: 24, requests: nil, seconds: nil, caller: "10.1.1.1", post: nil)
  Array.new(clients) do |i|
    Thread.new do
      Net::HTTP.start("127.0.0.1", API[i % API.size]) do |http|
        finish = seconds && now + seconds
        results = []
        until finish ? now > finish : results.size >= requests
          request = post ? Net::HTTP::Post.new(path, "Content-Type" => "application/json").tap { |r| r.body = post } : Net::HTTP::Get.new(path)
          request["X-Forwarded-For"] = caller
          started = now
          results << [ http.request(request).code.to_i, now - started ]
        end
        results
      end
    end
  end.flat_map(&:value)
end

def count(results, status = 200) = results.count { |code, _| code == status }
def slowest(results) = (results.map(&:last).max * 1000).round
def median(results) = (results.map(&:last).sort[results.size / 2] * 1000).round(1)
def asked = API.sum { |port| JSON.parse(Net::HTTP.get(URI("http://127.0.0.1:#{port}/v1/limits")))["counts"].fetch("redis", 0) }

# The first request after the pause finds out that Redis is back. Those beside it
# go on without, so a few more than the limit get through in that moment.
def notice = load("/api/fixed-window", clients: API.size, requests: 1, caller: "10.1.1.99")

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

begin
  File.write(File.join(DIR, "limits.yml"), RULES)
  redis_up
  API.each do |port|
    run(port, { "PORT" => port.to_s, "RAILS_ENV" => "production", "SECRET_KEY_BASE" => SecureRandom.hex(32), "RAILS_LOG_LEVEL" => "error", "RAILS_MAX_THREADS" => "8", "PIDFILE" => File.join(DIR, "#{port}.pid"),
                "REDIS_URL" => "redis://127.0.0.1:#{REDIS}/0", "RULES_FILE" => File.join(DIR, "limits.yml"), "INSTANCES" => API.size.to_s }, "bundle", "exec", "puma", "-C", "config/puma.rb")
  end
  API.each { |port| wait_for(port) }

  results = load("/api/sliding-log", requests: 100)
  check "exact: #{results.size} requests to 3 processes, limit 500, let through #{count(results)}", count(results) == 500

  started = now
  results = load("/api/token-bucket", seconds: 5)
  most = 100 + 200 * (now - started)
  check "rate: 200 a second and 100 at once, #{results.size} asked in 5 s, let through #{count(results)} (at most #{most.floor})", count(results).between?(most * 0.9, most)

  before = asked
  results = load("/api/sliding-window", requests: 200)
  check "leased: limit 3000, #{results.size} asked, let through #{count(results)}, Redis was asked #{asked - before} times", count(results).between?(2900, 3001) && asked - before < 700

  normal = load("/api/fixed-window", requests: 20, caller: "10.1.1.2")
  check "with Redis: #{count(normal)} of #{normal.size} let through, limit 5", count(normal) == 5

  # Frozen is worse than gone: the connection is there, but no answer ever comes.
  Process.kill("STOP", @pids[:redis])
  results = load("/api/fixed-window", seconds: 3, caller: "10.1.1.3")
  check "Redis frozen: all #{results.size} let through, half of them within #{median(results)} ms, slowest #{slowest(results)} ms", count(results) == results.size && median(results) < 50 && slowest(results) < 1000
  Process.kill("CONT", @pids[:redis])
  sleep 1.2
  notice
  results = load("/api/fixed-window", requests: 5, caller: "10.1.1.4")
  check "Redis answers again: #{count(results)} of #{results.size} let through, limit 5", count(results) == 5

  stop(:redis, "KILL")
  results = load("/api/search", requests: 30, caller: "10.1.1.5")
  check "Redis gone, each process counts for itself: #{count(results)} of #{results.size} let through, limit 300", count(results).between?(297, 303)
  results = load("/api/login", requests: 5, caller: "10.1.1.6", post: '{"email":"a@x.com","password":"x"}')
  check "Redis gone, login is closed: #{count(results, 503)} of #{results.size} got 503", count(results, 503) == results.size

  redis_up # an empty one, that doesn't know the script either
  sleep 1.2
  notice
  results = load("/api/fixed-window", requests: 5, caller: "10.1.1.7")
  check "a new Redis, empty: #{count(results)} of #{results.size} let through, limit 5", count(results) == 5
ensure
  @pids.keys.each { |name| stop(name) }
  FileUtils.rm_rf(DIR) unless @failed
end
puts "logs: #{DIR}" if @failed
exit(@failed ? 1 : 0)
