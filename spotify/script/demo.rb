# A month of a small Spotify, with the batch jobs killed halfway:
#
#   ruby script/demo.rb [LISTENERS]      (default 2,000; about two minutes)
#
# On a throwaway database (spotify_demo): simulated listeners play for ten
# weeks, including a fan who loops one song and three accounts that stream
# around the clock. Then the month is settled (once killed with -9 halfway),
# plays that were made offline arrive late, Discover Weekly is built (killed
# halfway too), scored against what the listeners went on to play, and the
# limits are raced from many threads at once. Every step checks itself.
ENV["SPOTIFY_DB"] = "spotify_demo"
ENV["AUDIO_DIR"] = File.expand_path("../tmp/demo/audio", __dir__)
ENV["RAILS_LOG_LEVEL"] = "warn"
ENV["DB_POOL"] = "30" # the races below hold 20 connections at once
ROOT = File.expand_path("..", __dir__)
LISTENERS = Integer(ARGV[0] || 2_000)

system("bin/rails", "db:drop", "db:create", "db:schema:load", chdir: ROOT, exception: true, out: File::NULL, err: File::NULL)
require_relative "../config/environment"
ActiveRecord::Base.logger = nil

$t0 = Time.now
$failed = false
def say(text) = puts(format("%6.1fs  %s", Time.now - $t0, text))

def check(ok, text)
  $failed = true unless ok
  puts "        #{ok ? 'ok  ' : 'FAIL'} #{text}"
end

def timed
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  result = yield
  [ result, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
end

# Runs Ruby in a second process and kills it with -9 once `ready` is true.
def kill_halfway(code, ready)
  pid = Process.spawn("bin/rails", "runner", code, chdir: ROOT, out: File::NULL, err: File::NULL)
  deadline = Time.now + 120
  sleep 0.05 until ready.() || Time.now > deadline
  Process.kill("KILL", pid)
  Process.wait(pid)
end

week = Date.new(2026, 12, 14) # a Monday: the build uses everything before it
world, seconds = timed { World.create!(listeners: LISTENERS, weeks: 10, now: week.to_time(:utc)) }
say format("%d listeners, %d tracks, %d plays over 10 weeks (%.0f s to simulate)", User.count, Track.count, Play.count, seconds)
# What autovacuum would have done by the time a month ends; without it the
# planner guesses badly right after the bulk insert, and settling takes 3x longer.
ActiveRecord::Base.connection.execute("ANALYZE")

# ---------------------------------------------------------------- royalties
october = Date.new(2026, 10, 1)
say "settle October, killed with -9 while the transaction runs"
kill_halfway("Royalties.settle(Date.new(2026, 10, 1))",
             -> { ActiveRecord::Base.connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE query LIKE '%WITH candidates AS%' AND state = 'active' AND pid <> pg_backend_pid()").to_i.positive? })
check Statement.count.zero? && Play.where.not(statement_id: nil).none?, "nothing half-settled: no statement, no play taken"

statement, seconds = timed { Royalties.settle(october) }
say format("settled again in %.1f s: %d streams paid, pool Rp %s", seconds, statement.streams, statement.pool_idr.to_fs(:delimited))
statement.not_counted.sort.each { |reason, n| puts format("        not paid: %-20s %8d", reason, n) }
lines = statement.lines.to_a
check lines.sum(&:amount_idr) == statement.pool_idr, "pro-rata lines add up to the pool, to the rupiah"
check lines.sum(&:user_centric_idr) == statement.pool_idr, "user-centric lines add up to the same pool"
farm_paid = Play.where(statement:, counted: true, track_id: world.farm_track).count
check farm_paid.zero?, "the stream farm's #{Play.where(track_id: world.farm_track).count} plays earned nothing (#{farm_paid} paid)"
looped = Play.where(statement:, user_id: world.loop_listener).group(:counted).count
check looped[true].to_i.positive? && looped[false].to_i.positive?, "the fan who loops a song: #{looped[true].to_i} paid, #{looped[false].to_i} over the daily repeats"
shift = lines.map { |l| [ l.rights_holder.name, l.user_centric_idr - l.amount_idr ] }.sort_by(&:last)
puts format("        user-centric instead: %s +Rp %s, %s -Rp %s", shift.last.first, shift.last.last.to_fs(:delimited), shift.first.first, (-shift.first.last).to_fs(:delimited))

say "plays made offline at the end of October arrive after it was settled"
late = world.listeners.reject { |l| l.id == world.loop_listener || world.farm_listeners.include?(l.id) }.first(200)
rows = late.flat_map do |listener|
  Array.new(3) do |i|
    { user_id: listener.id, event_id: SecureRandom.uuid, track_id: world.scenes_of(listener.id).first.tracks[i],
      started_at: Time.utc(2026, 10, 30, 20) + i.minutes, ms_played: 60_000, reason: "finished" }
  end
end
Play.insert_all!(rows)
november = Royalties.settle(Date.new(2026, 11, 1))
check november.late_streams == 600, "November's statement pays them: #{november.late_streams} late streams"
check Play.where(started_at: ...Date.new(2026, 12, 1)).where(statement_id: nil).none?, "every play up to November belongs to exactly one statement"
again = Royalties.settle(Date.new(2026, 11, 1))
check again.id == november.id && Statement.count == 2, "settling November again gives the same statement"
begin
  Royalties.settle(Date.new(2026, 12, 1))
  check false, "December can't be settled before it ends"
rescue AppError => e
  check e.code == "month_not_over", "December can't be settled before it ends (#{e.code})"
end

# ---------------------------------------------------------- discover weekly
say "build Discover Weekly for #{week}, killed with -9 halfway through the listeners"
kill_halfway("Recommender.build(Date.parse('#{week}'), batch: 100)",
             -> { RecommendationRun.find_by(week:)&.playlists.to_i >= LISTENERS / 2 })
run = RecommendationRun.find(week)
check run.status == "building", "after the kill: #{run.playlists} of #{LISTENERS} lists written, week not visible (status #{run.status})"
run, seconds = timed { Recommender.build(week) }
check run.status == "done" && run.playlists == LISTENERS, format("resumed and finished in %.1f s: %d lists, %d neighbour pairs", seconds, run.playlists, run.neighbors)
per_listener = DiscoverWeeklyEntry.where(week:).group(:user_id).count
check per_listener.size == LISTENERS && per_listener.values.max <= Recommender::SIZE, "every listener has one list of at most 30 (smallest #{per_listener.values.min})"

say "the listeners play the week; did the lists name what they went on to discover?"
world.history!(week.to_time(:utc), week.to_time(:utc) + 7.days)
scores = Evaluation.new(world, week).call
scores.each do |name, s|
  puts format("        %-16s hit rate %5.1f%%   recall %5.1f%%   from their own scenes %5.1f%%", name, s.hit_rate * 100, s.recall * 100, s.own_scene * 100)
end
check scores[:discover_weekly].hit_rate > 5 * scores[:most_popular].hit_rate, "Discover Weekly finds far more than the most popular tracks"

# ------------------------------------------------------------- the limits
say "races: 20 threads each, released at the same moment"
def race(count)
  ready = Queue.new
  go = Queue.new
  threads = Array.new(count) do |i|
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ready << true
        go.pop
        yield i
      rescue StandardError => e
        e
      end
    end
  end
  count.times { ready.pop }
  count.times { go << true }
  threads.map(&:value)
end

ana = User.find(late.first.id)
song = Track.find(world.scenes_of(ana.id).first.tracks.first)
Audio.store!(song, 160, "x" * 1_000)
batch = Array.new(50) { { "id" => SecureRandom.uuid, "track_id" => song.id, "started_at" => 1.hour.ago.iso8601, "ms_played" => 40_000, "reason" => "finished" } }
results = race(20) { PlayIngest.call(ana, batch) }
check results.sum(&:accepted) == 50 && results.sum(&:duplicates) == 950, "one batch of 50 sent 20 times at once: #{results.sum(&:accepted)} stored, #{results.sum(&:duplicates)} duplicates"

results = race(20) { |i| Offline.download(ana, "phone-#{i}", [ song.id ], "normal") }
check OfflineLicense.where(user: ana).distinct.count(:device_id) == 5, "20 new phones download at once: #{results.count { |r| r.is_a?(Array) }} get in, #{results.count { |r| r.is_a?(AppError) }} told too_many_devices"

playlist = Playlists.new(ana).create(name: "Everybody adds", collaborative: true)
friends = world.listeners.last(30).first(19).map { |l| User.find(l.id) }
friends.each { |friend| Playlists.new(ana).add_collaborator(playlist.id, friend.id) }
first = Playlists.new(ana).add(playlist.id, track_id: song.id)
people = [ ana, *friends ]
tracks = Track.limit(20).pluck(:id)
race(20) { |i| Playlists.new(people[i]).add(playlist.id, track_id: tracks[i], after: first.id) }
playlist.reload
order = playlist.items.pluck(:track_id)
check playlist.items_count == 21 && order.size == 21 && order.first == song.id,
      "20 people add after the same track at once: all #{order.size - 1} kept, the first stays first, version #{playlist.version}"

# ---------------------------------------------------------------- search
queries = %w[pop rock jazz] + [ "dangdut 2.3 song 4", "elektronic", "hip hop 1.1", "k-pop 3.5 sng 7" ]
times = queries.map { |q| timed { Search.call(q) }.last * 1_000 }
hit = Search.call("dangdutt 2.3 song 4")[:tracks].first
check hit && hit[:title] == "dangdut 2.3 song 4", "a typo still finds the track (\"dangdutt 2.3 song 4\" → #{hit&.dig(:title).inspect})"
say format("search over %d tracks: median %.1f ms, slowest %.1f ms", Track.count, times.sort[times.size / 2], times.max)

FileUtils.rm_rf(ENV.fetch("AUDIO_DIR"))
puts
puts $failed ? "SOMETHING FAILED" : "all checks passed"
exit($failed ? 1 : 0)
