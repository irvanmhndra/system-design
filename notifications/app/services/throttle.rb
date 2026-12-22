# Token bucket: providers cut you off above N messages a second, so we slow
# down ourselves. Holds up to one second's worth, refills all the time.
module Throttle
  # Returns 0 when you may go, or how many seconds to wait.
  TAKE = RedisScript.new(<<~LUA)
    local rate, now = tonumber(ARGV[1]), tonumber(ARGV[2])
    local tokens, at = unpack(redis.call("HMGET", KEYS[1], "tokens", "at"))
    tokens = math.min(rate, (tonumber(tokens) or rate) + math.max(0, now - (tonumber(at) or now)) * rate)
    local wait = 0
    if tokens >= 1 then tokens = tokens - 1 else wait = (1 - tokens) / rate end
    redis.call("HSET", KEYS[1], "tokens", tokens, "at", now)
    redis.call("EXPIRE", KEYS[1], 60)
    return tostring(wait)
  LUA

  def self.wait_for(provider, per_second:)
    TAKE.call([ "throttle:#{provider}" ], [ per_second, Time.current.to_f ]).to_f
  end
end
