# The whole system under load, while versions change and parts of it are killed:
#
#   ruby script/demo.rb
#
# Starts the API, three shards with two replicas each and the pipeline on a
# throwaway database (autocomplete_demo) with 100,000 phrases. For about 40
# seconds people type while a new version is built every few seconds, one node is
# killed, one frozen, and the pipeline killed. Meanwhile a new phrase becomes
# popular, a word is blocked and a version rolled back. No request may fail, and
# no answer may be incomplete.
require "etc"
require "json"
require "net/http"
require "securerandom"
require "fileutils"
require_relative "../lib/corpus"

ROOT = File.expand_path("..", __dir__)
PORT = 8115
LOGS = File.join(ROOT, "tmp/demo")
PHRASES = 100_000
TYPISTS = 6
ENV.update(
  "RAILS_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1", "ADMIN_TOKEN" => SecureRandom.hex(16), "RAILS_LOG_LEVEL" => "warn",
  "DATABASE_URL" => ENV.fetch("DEMO_DATABASE_URL", "postgresql://#{Etc.getpwuid.name}@127.0.0.1/autocomplete_demo"), "SNAPSHOT_DIR" => File.join(LOGS, "snapshots"),
  "BUILD_SECONDS" => "4", "NODE_TTL" => "2", "PORT" => PORT.to_s
)
FileUtils.mkdir_p(LOGS)
FileUtils.rm_f(Dir.glob(File.join(LOGS, "*.log")))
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

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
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

def start_node(shard, replica) = start("node#{shard}#{%w[a b][replica]}", "bin/node", "--shard", shard.to_s, "--port", (8160 + replica * 10 + shard).to_s)
def start_pipeline = start("pipeline", "bin/pipeline")

def call(verb, path, body = nil, session: nil, http: nil)
  request = Net::HTTP.const_get(verb.capitalize).new(path, "Content-Type" => "application/json", "Authorization" => "Bearer #{ENV['ADMIN_TOKEN']}")
  request["X-Session-Id"] = session if session
  request.body = JSON.generate(body) if body
  response = (http || Net::HTTP.new("127.0.0.1", PORT)).request(request)
  raise "#{verb} #{path}: #{response.code}" unless response.code.start_with?("2")

  response.body.to_s.empty? ? nil : JSON.parse(response.body)
end

def suggest(text) = call(:get, "/v1/suggestions?#{URI.encode_www_form(q: text)}")
def status = call(:get, "/v1/admin/status")

# Seconds until the block is true.
def wait(limit, what)
  started = now
  until yield
    abort "gave up waiting for #{what}; see tmp/demo/*.log" if now - started > limit
    sleep 0.05
  end
  (now - started).round(1)
end

# People typing: each asks for every beginning of a phrase, popular ones more often.
class Typists
  Sample = Struct.new(:at, :ms, :version, :problem)

  def initialize(count)
    corpus = Corpus.new(PHRASES)
    @stop = false
    @threads = Array.new(count) do |i|
      Thread.new do
        random = Random.new(i)
        samples = []
        http = Net::HTTP.start("127.0.0.1", PORT)
        until @stop
          phrase = corpus.pick(random)
          (1..[ phrase.length, 8 ].min).each { |n| samples << ask(http, phrase[0, n]) }
        end
        samples
      end
    end
  end

  def ask(http, text)
    started = now
    response = http.get("/v1/suggestions?#{URI.encode_www_form(q: text)}")
    ms = (now - started) * 1000
    answer = JSON.parse(response.body) if response.code == "200"
    problem = "HTTP #{response.code}" unless answer
    problem ||= "incomplete" unless answer["complete"]
    problem ||= "nothing for #{text.inspect} in version #{answer['version'].inspect} at #{(Time.now - $t0).round(2)} s" if answer["suggestions"].empty?
    problem ||= "wrong for #{text.inspect}" unless answer["suggestions"].all? { |s| s.start_with?(text) }
    Sample.new(started, ms, answer&.dig("version"), problem)
  rescue SystemCallError, IOError, Net::ReadTimeout => e
    http.finish if http.started?
    http.start
    Sample.new(started, (now - started) * 1000, nil, e.class.name)
  end

  def finish
    @stop = true
    @threads.flat_map(&:value).sort_by(&:at)
  end
end

def report(name, samples)
  times = samples.map(&:ms).sort
  at = ->(share) { times[(times.size * share).floor].round(1) }
  seconds = samples.last.at - samples.first.at
  say format("     %-34s %6d requests, %5d/s, p50 %.1f ms, p99 %.1f ms, slowest %.0f ms", name, times.size, times.size / seconds, at[0.5], at[0.99], times.last)
  at[0.99]
end

say "Preparing autocomplete_demo with #{PHRASES} phrases..."
system({ "DISABLE_DATABASE_ENVIRONMENT_CHECK" => "1" }, "bin/rails", "db:create", "db:schema:load", "autocomplete:reset[#{PHRASES}]", chdir: ROOT, exception: true, out: File::NULL)
start("api", "bin/rails", "server", "-p", PORT.to_s, "--pid", File.join(LOGS, "api.pid"))
2.times { |replica| 3.times { |shard| start_node(shard, replica) } }
start_pipeline
wait(30, "the API") { call(:get, "/v1/suggestions?q=") rescue nil }
say "The first version is active after #{wait(40, 'the first version') { status['active'] }} s"
first = status
wait(5, "the API to notice") { suggest("c")["version"] }
shards = first["snapshots"].find { |s| s["version"] == first["active"] }["shards"]
shards.each { |s| say "     shard from #{s['from'].inspect}: #{s['phrases']} phrases, #{s['bytes'] / 1024} KB" }

say "1. #{TYPISTS} people type as fast as they can; versions change every 4 seconds"
events = []
typists = Typists.new(TYPISTS)
sleep 8

say "2. Kill one node of shard 0, freeze one of shard 1, kill the pipeline"
events << now
kill("node0a")
Process.kill("STOP", -$children["node1a"])
kill("pipeline")
sleep 5
say "     they are back"
Process.kill("CONT", -$children["node1a"])
start_node(0, 0)
start_pipeline
wait(20, "all nodes") { status["nodes"].size == 6 }
events << now

say "3. 12,000 people search for something new"
Array.new(6) do
  Thread.new do
    http = Net::HTTP.start("127.0.0.1", PORT)
    2000.times { call(:post, "/v1/searches", { query: "Coffee  Eclipse" }, session: SecureRandom.uuid, http:) }
  end
end.each(&:join)
seconds = wait(30, "the new phrase") { suggest("co")["suggestions"].first == "coffee eclipse" }
say "ok   it is the first suggestion for \"co\" #{seconds} s after the last of them"

say "4. Block a word"
call(:post, "/v1/admin/blocked_terms", { term: "eclipse" })
seconds = wait(5, "the block") { !suggest("co")["suggestions"].include?("coffee eclipse") }
check "it is gone", seconds <= 1.5, "after #{seconds} s"

say "5. Go back to an older version"
old = status["snapshots"].select { |s| s["state"] == "ready" }.last["version"]
from = status["active"]
call(:post, "/v1/admin/snapshots/#{old}/activate")
seconds = wait(20, "the rollback") { suggest("co")["version"] == old }
check "from version #{from} to #{old}", true, "#{seconds} s"
sleep 5
check "new builds leave it alone", status["active"] == old
call(:delete, "/v1/admin/pin")
wait(20, "a new version") { status["active"] > from }

samples = typists.finish
say "Results"
calm, rest = samples.partition { |s| s.at < events[0] }
trouble, after = rest.partition { |s| s.at < events[1] }
report("versions changing", calm)
report("a node dead, one frozen", trouble)
report("afterwards", after)
problems = samples.filter_map(&:problem)
check "no request failed, and every answer was complete", problems.empty?, problems.tally.first(5).inspect
versions = samples.filter_map(&:version).uniq
check "versions changed under load", versions.size >= 4, "#{versions.size} versions"

puts
puts $failures.empty? ? "All checks passed." : "FAILED: #{$failures.join(', ')}"
exit($failures.empty? ? 0 : 1)
