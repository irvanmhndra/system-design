# Two API servers, 8 game servers that send results (some twice), and in the middle:
# one API server is killed, and Redis is replaced by an empty one.
require "bundler/setup"
require "net/http"
require "tmpdir"
require_relative "../lib/leaderboard"

URL = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/leaderboard_test")
raise "the demo empties the database: use one that ends in _test" unless URL.end_with?("_test")

DIR = Dir.mktmpdir
Leaderboard::Store.prepare(URL)
db = PG.connect(URL)
db.exec("TRUNCATE results, totals")
wait = lambda do |port|
  100.times do
    TCPSocket.new("127.0.0.1", port).close
    break
  rescue SystemCallError
    sleep 0.05
  end
end
start_redis = -> { spawn("redis-server", "--port", "8348", "--save", "", "--dir", DIR, out: File::NULL).tap { wait.(8348) } }
start_api = ->(port) { spawn({ "DATABASE_URL" => URL, "REDIS_URL" => "redis://127.0.0.1:8348", "PORT" => port.to_s, "TICK" => "1" }, "bin/server", out: File::NULL, err: File::NULL).tap { wait.(port) } }
redis = start_redis.()
apis = [ 8341, 8342 ].to_h { |port| [ port, start_api.(port) ] }

sent, repeated, blind = Queue.new, Queue.new, Queue.new
running = true
games = Array.new(8) do |game|
  Thread.new do
    random, match, open = Random.new(game), 0, {}
    while running
      match += 1
      result = [ "g#{game}-#{match}", "p#{(random.rand**2 * 3000).to_i}", random.rand(1..50) ]
      tries = random.rand < 0.1 ? 2 : 1 # now and then the answer gets lost
      while tries.positive?
        port = [ 8341, 8342 ].sample(random:)
        begin
          http = open[port] ||= Net::HTTP.start("127.0.0.1", port, read_timeout: 3, max_retries: 0)
          tries -= 1 if http.post("/v1/matches/#{result[0]}/results", JSON.generate(player: result[1], points: result[2])).code == "200"
        rescue SystemCallError, IOError, Timeout::Error
          open.delete(port)
          repeated << 1
          sleep 0.02
        end
      end
      sent << result
    end
  end
end
viewer = Thread.new do
  Net::HTTP.start("127.0.0.1", 8342) do |http|
    while running
      blind << 1 if http.get("/v1/boards/all/top").code == "503"
      sleep 0.02
    end
  end
end

sleep 3
Process.kill(:KILL, apis[8341])
Process.wait(apis[8341])
puts "killed an API server"
sleep 1
apis[8341] = start_api.(8341)
sleep 1
Process.kill(:KILL, redis)
Process.wait(redis)
redis = start_redis.()
puts "replaced Redis by an empty one"
sleep 4
running = false
[ *games, viewer ].each(&:join)
sleep 2.5 # two ticks

results = Array.new(sent.size) { sent.pop }
mine = results.each_with_object(Hash.new(0)) { |(_, player, points), sum| sum[player] += points }
truth = db.exec("SELECT player_id, points FROM totals WHERE board = 'all' ORDER BY points DESC, reached_at, player_id").values.map { |player, points| [ player, points.to_i ] }
ranks = Leaderboard::Ranks.new("redis://127.0.0.1:8348")
shown = truth.map { |player, _| ranks.rank("all", player) }
# The same by hand: points down, then time up. Equal in both is the same rank.
order = db.exec("SELECT rank() OVER (ORDER BY points DESC, date_trunc('second', reached_at)) FROM totals WHERE board = 'all' ORDER BY points DESC, reached_at, player_id").column_values(0).map(&:to_i)
puts "#{results.size} results for #{truth.size} players, #{repeated.size} requests repeated after an error"
puts "the board was away for about #{(blind.size * 0.02).round(1)} s"
checks = {
  "Postgres has every point that was sent, once" => truth.to_h == mine,
  "Redis has the same points as Postgres" => shown.map { _1&.values_at(:player, :points) } == truth,
  "every rank is right" => shown.map { _1&.fetch(:rank) } == order
}
checks.each { |name, ok| puts "#{ok ? "ok " : "BAD"} #{name}" }
[ redis, *apis.values ].each { |pid| Process.kill(:TERM, pid) }
[ redis, *apis.values ].each { |pid| Process.wait(pid) }
FileUtils.rm_rf(DIR)
exit 1 unless checks.values.all?
