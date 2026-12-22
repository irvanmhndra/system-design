# Circuit breaker, one per provider. After 5 failures in a row we stop calling
# it for 30 seconds: waiting for timeouts from a dead provider would tie up
# every worker, and hammering it doesn't help it recover.
#
# closed (normal) -> open (don't call) -> half-open (one call to test it)
module Breaker
  THRESHOLD = 5
  OPEN_FOR = 30 # seconds

  # When the open period is over, exactly one caller gets through: SET NX is the
  # ticket. Its result decides whether the breaker closes or opens again.
  ALLOW = RedisScript.new(<<~LUA)
    if tonumber(redis.call("GET", KEYS[1]) or 0) < tonumber(ARGV[1]) then return 1 end
    if redis.call("SET", KEYS[2], 1, "NX", "EX", ARGV[2]) then return 1 end
    return 0
  LUA

  FAILED = RedisScript.new(<<~LUA)
    local failures = redis.call("INCR", KEYS[1])
    redis.call("EXPIRE", KEYS[1], 600)
    if failures >= tonumber(ARGV[1]) then redis.call("SET", KEYS[2], 1, "EX", ARGV[2]) end
    return failures
  LUA

  def self.allow?(provider) = ALLOW.call(keys(provider), [ THRESHOLD, OPEN_FOR ]) == 1
  def self.failed(provider) = FAILED.call(keys(provider), [ THRESHOLD, OPEN_FOR ])
  def self.succeeded(provider) = Sidekiq.redis { |redis| redis.call("DEL", *keys(provider)) }

  def self.keys(provider) = [ "breaker:#{provider}:failures", "breaker:#{provider}:closed_to_calls" ]
  private_class_method :keys
end
