# The whole platform while its parts are killed:
#
#   ruby script/demo.rb
#
# Starts the API and three workers on a throwaway database (youtube_demo), then:
# uploads a 30-second video in chunks and kills the API halfway (the upload goes
# on where it was); sends a chunk twice; uploads a file with the wrong checksum
# and a file that isn't a video; while the video is processed, kills one worker
# (its tasks are taken over when their lease runs out) and freezes another one
# past its lease (when it wakes up, its late result is refused). Then it plays
# every rendition with ffmpeg through the signed links, and counts views from
# many sessions at once.
require "json"
require "net/http"
require "securerandom"
require "digest"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
PORT = 8113
LOGS = File.join(ROOT, "tmp/demo")
ENV.update(
  "YOUTUBE_DB" => "youtube_demo", "STORAGE_DIR" => File.join(LOGS, "storage"), "PORT" => PORT.to_s, "RAILS_LOG_LEVEL" => "warn",
  "SEGMENT_SECONDS" => "2", "RENDITIONS" => "240p,360p,480p,720p", "TASK_LEASE_SECONDS" => "3", "TASK_RETRY_SECONDS" => "1",
  "CHUNK_BYTES" => (256 * 1024).to_s, "FFMPEG_PRESET" => "veryfast"
)
FileUtils.mkdir_p(LOGS)
FileUtils.rm_f(Dir.glob(File.join(LOGS, "*.log"))) # the checks read this run's logs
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
def rails(*args) = system("bin/rails", *args, chdir: ROOT, exception: true, out: File::NULL)

def start(name, *command)
  log = File.join(LOGS, "#{name}.log")
  $children[name] = Process.spawn(*command, chdir: ROOT, out: [ log, "a" ], err: [ log, "a" ], pgroup: true)
end

# The whole process group: the worker and its ffmpeg, as when a machine dies.
def kill(name)
  Process.kill("KILL", -$children.fetch(name))
  Process.wait($children.delete(name))
end

def http = Net::HTTP.new("127.0.0.1", PORT).tap { |h| h.read_timeout = 10 }

def api(method, path, body = nil, headers: {}, raw: false)
  klass = { get: Net::HTTP::Get, post: Net::HTTP::Post, patch: Net::HTTP::Patch, head: Net::HTTP::Head }.fetch(method)
  request = klass.new(path, { "Authorization" => "Bearer #{$token}" }.merge(headers))
  if raw
    request.body = body
    request["Content-Type"] = "application/offset+octet-stream"
  elsif body
    request.body = JSON.generate(body)
    request["Content-Type"] = "application/json"
  end
  response = http.request(request)
  [ response, response.body.to_s.empty? || !response.content_type.to_s.include?("json") ? nil : JSON.parse(response.body) ]
end

def wait_for_api
  60.times do
    return if http.get("/up").code == "200"
  rescue SystemCallError, Net::ReadTimeout
    sleep 0.3
  end
  abort "the API didn't start; see tmp/demo/api.log"
end

def start_api = start("api", "bin/rails", "server", "-p", PORT.to_s, "--pid", File.join(LOGS, "api.pid"))

# A resumable upload, as a client on a bad connection does it. on_chunk may break things.
def upload(path, sha256: nil, title: nil, on_chunk: nil)
  data = File.binread(path)
  _, upload = api(:post, "/v1/uploads", { filename: File.basename(path), size: data.bytesize, sha256: sha256 || Digest::SHA256.hexdigest(data), title:, visibility: "public" })
  offset = 0
  chunks = 0
  while offset < data.bytesize
    on_chunk&.call(chunks += 1, offset, upload["id"])
    begin
      response, body = api(:patch, "/v1/uploads/#{upload['id']}", data.byteslice(offset, 256 * 1024), headers: { "Upload-Offset" => offset.to_s }, raw: true)
      return [ response, body ] unless %w[200 409].include?(response.code) || body.nil?

      offset = Integer(response["Upload-Offset"]) # also on 409: where the server is
      return [ response, body ] if response.code == "409" && body.dig("error", "code") != "offset_mismatch"
    rescue SystemCallError, EOFError, Net::ReadTimeout, IOError => e
      say "     connection lost (#{e.class}); asking the server where to go on"
      wait_for_api
      response, = api(:head, "/v1/uploads/#{upload['id']}")
      offset = Integer(response["Upload-Offset"])
      say "     the server has #{offset} bytes; going on from there"
    end
  end
  [ response, body ]
end

def video_state(id) = api(:get, "/v1/videos/#{id}")[1]

say "Preparing the youtube_demo database and test videos..."
rails "db:create", "db:schema:load", "youtube:reset"
video = File.join(LOGS, "clip.mp4")
unless File.exist?(video)
  system("ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30", "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000",
         "-t", "30", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", video, exception: true)
end
junk = File.join(LOGS, "notes.mp4")
File.write(junk, "these are my notes, not a video\n" * 500)

start_api
wait_for_api
3.times { |i| start("worker#{i}", "bin/worker", "--threads", "1") }
$token = JSON.parse(`cd #{ROOT} && bin/rails 'youtube:channel[Demo channel]'`)["token"]
say "API on :#{PORT}, three workers, one channel"

say "1. Upload #{File.size(video) / 1024} KB in 256 KB chunks; the API is killed halfway, and one chunk is sent twice"
response, body = upload(video, title: "Test pattern", on_chunk: lambda do |n, offset, id|
  if n == 8
    kill("api")
    start_api
  elsif n == 12
    again, = api(:patch, "/v1/uploads/#{id}", "x", headers: { "Upload-Offset" => (offset - 1).to_s }, raw: true)
    say "     a chunk sent again for byte #{offset - 1}: #{again.code}, the server is at #{again['Upload-Offset']}"
  end
end)
check "the upload completed despite the restart", body&.fetch("state", nil) == "complete", body.inspect[0, 120]
main = body["video_id"]

say "2. A file whose checksum isn't the one announced"
response, body = upload(video, sha256: "0" * 64)
check "refused with checksum_mismatch", body&.dig("error", "code") == "checksum_mismatch", response.code

say "3. A file that isn't a video"
_, body = upload(junk, title: "Notes")
bad = body["video_id"]

say "4. While the video is processed: kill worker0, freeze worker1 past its lease"
sleep 1.5
kill("worker0")
say "     worker0 killed (kill -9, with its ffmpeg)"
log1 = File.join(LOGS, "worker1.log")
lines = File.readlines(log1).size
sleep 0.05 until File.readlines(log1).size > lines # it just took a task
Process.kill("STOP", -$children["worker1"])
say "     worker1 frozen in the middle of a task"
sleep 5
Process.kill("CONT", -$children["worker1"])
say "     worker1 woke up"
start("worker0", "bin/worker", "--threads", "1")

deadline = Time.now + 180
sleep 1 until (state = video_state(main))["state"] != "processing" && state["renditions"].none? { |r| r["state"] == "pending" } || Time.now > deadline
check "the video is ready in every rendition", state["state"] == "ready" && state["renditions"].map { |r| r["state"] }.uniq == [ "ready" ],
      state["renditions"].map { |r| "#{r['name']} #{r['state']}" }.join(", ")
wake = Time.now + 20
sleep 0.2 until File.read(log1).include?("lost task") || Time.now > wake # it finishes its ffmpeg, then tries to commit
lost = File.read(log1).scan("lost task").size
check "worker1's late work was refused (fencing)", lost >= 1, "#{lost} task(s) lost by worker1"
retaken = Dir.glob(File.join(LOGS, "worker*.log")).sum { |f| File.read(f).scan(/\(attempt [2-9]\)/).size }
check "tasks of the dead and the frozen worker were taken over", retaken >= 1, "#{retaken} second attempts"
notes = video_state(bad)
check "the file that isn't a video failed at once", notes["state"] == "failed", notes["error"]

say "5. Play every rendition through the signed links"
_, play = api(:get, "/v1/videos/#{main}/play")
master = "http://127.0.0.1:#{PORT}#{play['master_url']}"
play["renditions"].each_index do |i|
  out = IO.popen([ "ffmpeg", "-nostdin", "-v", "warning", "-i", master, "-map", "0:p:#{i}", "-f", "null", "-" ], err: %i[child out], &:read)
  check "#{play['renditions'][i]} decodes without a warning", out.empty?, out.lines.first&.strip
end
forged = http.get("/media/#{main}/240p/seg_00000.ts?exp=#{Time.now.to_i + 60}&sig=#{'0' * 32}")
check "a forged link is refused", forged.code == "403", forged.code

say "6. 600 views from 150 sessions, 30 at a time"
sessions = Array.new(150) { SecureRandom.uuid }
counted = Queue.new
Array.new(30) do |t|
  Thread.new { 20.times { |n| counted << api(:post, "/v1/videos/#{main}/views", { session_id: sessions[(t * 20 + n) % 150] })[1]["counted"] } }
end.each(&:join)
counted = Array.new(counted.size) { counted.pop }.count(true)
sleep 4.5 # the workers move counts every 2 seconds
check "each session counted once", counted == 150 && video_state(main)["view_count"] == 150, "#{counted} counted, view_count #{video_state(main)['view_count']}"

puts
puts $failures.empty? ? "All checks passed." : "FAILED: #{$failures.join(', ')}"
exit($failures.empty? ? 0 : 1)
