# A Lua script runs in Redis as one step, so "read, decide, write" can't
# interleave with another worker's.
class RedisScript
  def initialize(source)
    @source = source
    @sha = Digest::SHA1.hexdigest(source)
  end

  def call(keys, args)
    Sidekiq.redis do |redis|
      redis.call("EVALSHA", @sha, keys.size, *keys, *args)
    rescue RedisClient::CommandError => e
      raise unless e.message.start_with?("NOSCRIPT")

      redis.call("EVAL", @source, keys.size, *keys, *args)
    end
  end
end
