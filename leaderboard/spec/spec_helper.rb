require_relative "../lib/leaderboard"

DATABASE = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/leaderboard_test")
REDIS = ENV.fetch("REDIS_URL", "redis://127.0.0.1:8349")
raise "these specs empty the database: use one that ends in _test" unless DATABASE.split("?").first.end_with?("_test")

module Helpers
  Clock = Struct.new(:now) { def call = now }

  def redis = @redis ||= RedisClient.new(url: REDIS)
  def clock = @clock ||= Clock.new(Time.utc(2026, 12, 25, 12))
  def store = @store ||= Leaderboard::Store.new(DATABASE)
  def ranks = @ranks ||= Leaderboard::Ranks.new(REDIS, prefix: "lbtest")
  def service = @service ||= Leaderboard::Service.new(store, ranks, clock:)
  def names(rows) = rows.map { |row| row[:player] }
  def lose_redis = redis.call("KEYS", "lbtest:*").each { |key| redis.call("DEL", key) }
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.include Helpers
  config.before(:suite) { Leaderboard::Store.prepare(DATABASE) }
  config.before do
    PG.connect(DATABASE).tap { |db| db.exec("TRUNCATE results, totals") }.close
    lose_redis
  end
end
