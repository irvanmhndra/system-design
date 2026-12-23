# A Lua script runs in Redis as one step: "check, then write" can't be split by
# another request in between.
class RedisScript
  def initialize(source)
    @source = source
    @sha = Digest::SHA1.hexdigest(source)
  end

  def call(keys, args)
    Pipeline.redis.call("EVALSHA", @sha, keys.size, *keys, *args)
  rescue RedisClient::CommandError => e
    raise unless e.message.start_with?("NOSCRIPT")

    Pipeline.redis.call("EVAL", @source, keys.size, *keys, *args)
  end
end
