# One shared Redis connection (cache, counters, rate limits, timelines).
module RedisStore
  def self.client = @client ||= Redis.new(url: Rails.configuration.x.redis_url)
end
