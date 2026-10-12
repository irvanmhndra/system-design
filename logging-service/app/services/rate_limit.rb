# Fixed-window counter in Redis: INCRBY the cost into this minute's key.
module RateLimit
  def self.allow?(key, cost: 1, limit:, period: 60)
    window = Time.now.to_i / period
    redis_key = "rl:#{key}:#{window}"
    count, = RedisStore.client.multi do |m|
      m.incrby(redis_key, cost)
      m.expire(redis_key, period * 2)
    end
    count <= limit
  end
end
