# The whole pipeline under load, while its parts are killed:
#
#   ruby script/demo.rb
#
# Starts the API, three aggregators and an archiver on a throwaway database
# (ad_clicks_demo), sends clicks for 24 seconds and meanwhile kills an aggregator,
# freezes another one, and restarts the archiver and the API. Then it checks that
# every click was counted exactly once, except retries that came after the click
# ids were forgotten, and that reconciliation from the archive corrects those.
require "json"
require "net/http"
require "securerandom"
require "time"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
PORT = 8111
ENV.update(
  "AD_CLICKS_DB" => "ad_clicks_demo", "ARCHIVE_DIR" => File.join(ROOT, "tmp/demo/archive"),
  "WINDOW_SECONDS" => "10", "LATENESS_SECONDS" => "3", "LEASE_SECONDS" => "2", "DEDUP_SECONDS" => "6",
  "PORT" => PORT.to_s, "RAILS_LOG_LEVEL" => "warn"
)
LOGS = File.join(ROOT, "tmp/demo")
FileUtils.mkdir_p(LOGS)
$t0 = Time.now
$children = {}
# Whatever happens, nothing keeps running afterwards.
at_exit do
  $children.each_value do |pid|
    Process.kill("KILL", -pid)
    Process.wait(pid)
  rescue StandardError
    nil
  end
end

def say(message) = puts(format("%5.1fs  %s", Time.now - $t0, message))

def rails(*args) = system("bin/rails", *args, chdir: ROOT, exception: true, out: File::NULL)

def start(name, *command)
  log = File.join(LOGS, "#{name}.log")
  $children[name] = Process.spawn(*command, chdir: ROOT, out: [ log, "a" ], err: [ log, "a" ], pgroup: true)
end

def signal(name, sig) = Process.kill(sig, $children.fetch(name))

def kill(name)
  signal(name, "KILL")
  Process.wait($children.delete(name))
end

def api(method, path, body = nil, key: $key)
  http = Net::HTTP.new("127.0.0.1", PORT)
  request = method == :get ? Net::HTTP::Get.new(path) : Net::HTTP::Post.new(path, "Content-Type" => "application/json")
  request["Authorization"] = "Bearer #{key}" if key
  request.body = JSON.generate(body) if body
  JSON.parse(http.request(request).body)
end

def wait_for_api
  100.times do
    return if Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")).code == "200"
  rescue StandardError
    sleep 0.1
  end
  abort "the API didn't start"
end

def owners = api(:get, "/v1/pipeline")["partitions"].map { |p| p["aggregator"]["owner"] }

say "preparing ad_clicks_demo"
rails("db:prepare")
rails("demo:reset")
FileUtils.rm_rf(Dir.glob(File.join(LOGS, "*.log")))
setup = IO.popen({ "ADS" => "20" }, [ "bin/rails", "demo:advertiser[Demo]" ], chdir: ROOT, &:read)
demo = JSON.parse(setup.lines.last)
$key = demo["key"]
ADS = demo["ads"]

start("api", "bin/rails", "server", "-p", PORT.to_s)
wait_for_api
start("aggregator-a", "bin/aggregator", "--max", "4")
start("aggregator-b", "bin/aggregator", "--max", "4")
sleep 0.1 until owners.compact.size == 8
start("aggregator-c", "bin/aggregator", "--max", "8")
start("archiver", "bin/archiver")
say "API, aggregators A and B (4 partitions each), C (standby) and the archiver are up"

# --- load ------------------------------------------------------------------

truth = Hash.new(0) # [ad, window start ms, country] => clicks, each click id once
accepted_ids = {}
reaccepted = 0 # retries after the ids were forgotten: the stream counts them twice
resend_queue = Queue.new
lock = Mutex.new
stop = false
sent = 0
retries = 0
latencies = []

record = lambda do |batch, results|
  lock.synchronize do
    results.zip(batch).each do |result, click|
      # "duplicate" for a click we never saw accepted: an earlier try got in,
      # and its answer was lost when the API was killed.
      next unless result["status"] == "accepted" || (result["status"] == "duplicate" && !accepted_ids[click["click_id"]])

      if accepted_ids[click["click_id"]]
        reaccepted += 1
      else
        accepted_ids[click["click_id"]] = true
        at = (Time.iso8601(click["occurred_at"]).to_r * 1000).floor
        truth[[ click["ad_id"], at - at % 10_000, click["country"] ]] += 1
      end
    end
  end
end

threads = Array.new(12) do
  Thread.new do
    http = nil
    until stop
      batch = Array.new(50) do
        if (old = (resend_queue.pop(true) rescue nil)) && Time.now >= old[0] then old[1]
        else
          resend_queue << old if old
          ad = rand < 0.4 ? ADS[0] : ADS.sample
          at = Time.now - (rand < 0.03 ? rand(20.0..40.0) : rand(0.0..1.0)) # some come late
          click = { "click_id" => SecureRandom.uuid, "ad_id" => ad, "occurred_at" => at.utc.iso8601(3), "country" => %w[ID SG MY TH][rand(4)] }
          resend_queue << [ Time.now + 8, click ] if rand < 0.02 # the app sends it again, much later
          click
        end
      end
      begin
        http ||= Net::HTTP.start("127.0.0.1", PORT)
        request = Net::HTTP::Post.new("/v1/clicks", "Content-Type" => "application/json")
        request.body = JSON.generate(clicks: batch)
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        response = http.request(request)
        raise "status #{response.code}" unless response.code == "202"

        results = JSON.parse(response.body)["results"]
        lock.synchronize do
          latencies << Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
          sent += batch.size
        end
        record.call(batch, results)
        # The ones the API couldn't take now, again (same ids: safe)
        results.zip(batch).each { |result, click| resend_queue << [ Time.now, click ] if result["status"] == "retry_later" }
      rescue StandardError
        # The API is down or the connection broke: send the same batch again.
        # Some of it may have arrived; those come back as duplicates.
        lock.synchronize { retries += 1 }
        http = nil
        sleep 0.2
        retry unless stop
      end
    end
  end
end

chaos = [
  [ 4, "kill -9 aggregator A", -> { kill("aggregator-a") } ],
  [ 8, "freeze aggregator B (SIGSTOP); its leases run out, C takes over", -> { signal("aggregator-b", "STOP") } ],
  [ 12, "wake B up (SIGCONT): it must find out it was replaced", -> { signal("aggregator-b", "CONT") } ],
  [ 15, "kill -9 the archiver", -> { kill("archiver") } ],
  [ 18, "start the archiver again", -> { start("archiver", "bin/archiver") } ],
  [ 20, "kill -9 the API and start it again", -> { kill("api"); start("api", "bin/rails", "server", "-p", PORT.to_s) } ]
]
chaos.each do |at, message, action|
  sleep [ $t0 + at - Time.now, 0 ].max
  say message
  action.call
end
sleep [ $t0 + 24 - Time.now, 0 ].max
stop = true
threads.each(&:join)
load_seconds = Time.now - $t0
wait_for_api
sorted = latencies.sort
say format("load stopped: %d clicks sent (%.0f/s), %d unique accepted, %d batches resent after errors, p50 %.0f ms, p99 %.0f ms",
           sent, sent / load_seconds, accepted_ids.size, retries, sorted[sorted.size / 2] * 1000, sorted[(sorted.size * 0.99).floor] * 1000)

# --- wait until every window is final ---------------------------------------

last_window_end = truth.keys.map { |_, start, _| start }.max + 10_000
loop do
  state = api(:get, "/v1/pipeline")
  behind = state["partitions"].sum { |p| p["aggregator"]["seconds_behind"] + p["archiver"]["seconds_behind"] }
  break if Time.iso8601(state["final_until"]).to_r * 1000 >= last_window_end && behind.zero?

  sleep 0.5
end
say "every window is final"

from = Time.at((truth.keys.map { |_, start, _| start }.min / 1000) - 60).utc
to = Time.at(last_window_end / 1000 + 60).utc
counted = lambda do
  ADS.to_h do |ad|
    report = api(:get, "/v1/ads/#{ad}/clicks?from=#{from.iso8601}&to=#{to.iso8601}")
    [ ad, [ report["total"], report["windows"].sum { |w| w["late_clicks"] } ] ]
  end
end
expected = Hash.new(0)
truth.each { |(ad, _, _), clicks| expected[ad] += clicks }

stream = counted.call
over = ADS.sum { |ad| stream[ad][0] - expected[ad] }
late = stream.values.sum(&:last)
say "stream counts: #{stream.values.sum(&:first)}, truth #{expected.values.sum}, over by #{over}, #{late} counted as late"
say "retries accepted after their ids were forgotten: #{reaccepted}"
problems = []
problems << "over-count #{over} isn't the #{reaccepted} late retries" unless over == reaccepted

out = IO.popen({ "FIX" => "1" }, [ "bin/rails", "clicks:reconcile[#{from.iso8601},#{to.iso8601}]" ], chdir: ROOT, &:read)
result = JSON.parse(out)
say "reconcile from the archive: #{result['differences']} rows differ by #{result['clicks_moved']} clicks, corrected"
fixed = counted.call
wrong = ADS.reject { |ad| fixed[ad][0] == expected[ad] }
problems << "after reconciling, ads #{wrong.inspect} are still wrong" if wrong.any?
say "after reconciling: #{fixed.values.sum(&:first)} counted, truth #{expected.values.sum}#{wrong.empty? ? ', every ad exact' : ''}"

fenced = File.read(File.join(LOGS, "aggregator-b.log")).scan(/fenced: partition (\d+)/).flatten
say "aggregator B was fenced on partitions #{fenced.uniq.sort.join(', ')}"
problems << "aggregator B was never fenced" if fenced.empty?
top = api(:get, "/v1/top?seconds=60&limit=3")
say "top ads of the last minute: #{top['ads'].map { |a| "#{a['name']} (#{a['clicks']})" }.join(', ')}"
if problems.empty?
  puts "\nOK: exactly once, except retries after the dedup window; the batch path fixed those."
else
  puts "\nFAILED:\n  #{problems.join("\n  ")}"
  exit 1
end
