# One shared Redis connection (cache, counters, rate limits, timelines).
module RedisStore
  def self.client = @client ||= Redis.new(url: Rails.configuration.x.redis_url, timeout: 0.25)

  # For what a redirect can do without: nil instead of an error when Redis is away.
  def self.optional
    yield
  rescue Redis::BaseConnectionError => e
    Rails.logger.warn("redis unavailable: #{e.class}")
    nil
  end
end
