# One million players: ranks from Postgres against ranks from Redis.
require "bundler/setup"
require_relative "../lib/leaderboard"

URL = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/leaderboard_test")
REDIS = ENV.fetch("REDIS_URL", "redis://127.0.0.1:8349")
raise "use a database that ends in _test" unless URL.end_with?("_test")

COUNT = Integer(ENV.fetch("PLAYERS", 1_000_000))
clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
measure = lambda do |name, times, &work|
  took = Array.new(times) { from = clock.(); work.call; clock.() - from }.sort
  puts "  %-44s %9.2f ms" % [ name, took[times / 2] * 1000 ]
end

Leaderboard::Store.prepare(URL)
db = PG.connect(URL)
db.exec("TRUNCATE results, totals")
db.exec("SELECT setseed(0.5)")
db.exec("INSERT INTO totals SELECT 'all', 'p' || n, 1 + (random() ^ 3 * 1000000)::int, '2026-06-01'::timestamptz + n * interval '1 second' FROM generate_series(1, #{COUNT}) n")
db.exec("CREATE INDEX bench_points ON totals (board, points DESC, reached_at)")
db.exec("VACUUM ANALYZE totals")

store, ranks = Leaderboard::Store.new(URL), Leaderboard::Ranks.new(REDIS, prefix: "lbbench")
used = -> { RedisClient.new(url: REDIS).call("INFO", "memory")[/used_memory:(\d+)/, 1].to_i }
before = used.()
from = clock.()
ranks.rebuild { |put| store.each_total([ "all" ]) { |rows| put.(rows) } }
puts "rebuild of #{COUNT} players: #{(clock.() - from).round(1)} s"
bytes = used.() - before
puts "memory in Redis: #{bytes / 1_000_000} MB"

rank = "SELECT count(*) + 1 FROM totals WHERE board = 'all' AND (points > $1 OR points = $1 AND reached_at < $2)"
place = ->(n) { db.exec_params("SELECT player_id, points, reached_at FROM totals WHERE board = 'all' ORDER BY points DESC, reached_at OFFSET $1 LIMIT 1", [ n ]).values[0] }
{ "near the top" => 100, "in the middle" => COUNT / 2, "at the end" => COUNT - 100 }.each do |where, n|
  player, points, at = place.(n)
  puts "a player #{where}"
  db.exec("SET enable_indexscan = off; SET enable_indexonlyscan = off; SET enable_bitmapscan = off")
  measure.("Postgres, no index", 5) { db.exec_params(rank, [ points, at ]) }
  db.exec("RESET ALL")
  measure.("Postgres, index", 21) { db.exec_params(rank, [ points, at ]) }
  measure.("Redis, 4 parts", 501) { ranks.rank("all", player) }
  measure.("Redis, with 5 neighbours on each side", 501) { ranks.around("all", player, 5) }
end
puts "for everybody"
measure.("top 10, Postgres, index", 101) { db.exec("SELECT player_id, points FROM totals WHERE board = 'all' ORDER BY points DESC, reached_at LIMIT 10") }
measure.("top 10, Redis", 501) { ranks.top("all", 10) }
service = Leaderboard::Service.new(store, ranks)
number = 0
measure.("record a result, both, three boards", 1001) { service.record("bench-#{number += 1}", "p#{rand(1..COUNT)}", 5) }
db.exec("DROP INDEX bench_points; TRUNCATE results, totals")
RedisClient.new(url: REDIS).then { |it| it.call("FLUSHDB") }
