# Fixed-window rate limit in Redis: INCR a counter per window, expire it.
# Simple and atomic across servers. (Sliding window / token bucket are
# smoother — see gojek/practice/ruby/11-rate-limiter.)
module RateLimit
  module_function

  def allow?(key, limit:, period:)
    window = Time.current.to_i / period
    redis_key = "rl:#{key}:#{window}"
    count = RedisStore.client.multi do |tx|
      tx.incr(redis_key)
      tx.expire(redis_key, period)
    end.first
    count <= limit
  end
end
