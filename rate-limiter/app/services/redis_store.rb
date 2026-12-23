# The counters that all processes share.
class RedisStore
  SCRIPT = File.read(File.join(__dir__, "check.lua")).freeze
  SHA = Digest::SHA1.hexdigest(SCRIPT).freeze

  # remaining, retry_ms and reset_ms as in check.lua. taken: more than the cost is a lease.
  Result = Data.define(:ok, :taken, :remaining, :retry_ms, :reset_ms)

  def initialize
    settings = Limits.settings
    @redis = RedisClient.config(url: settings.redis_url, timeout: settings.redis_timeout, reconnect_attempts: 0)
                        .new_pool(size: Integer(ENV.fetch("REDIS_POOL", 20)), timeout: settings.redis_timeout)
  end

  attr_reader :redis

  # Returns [allowed, results in the order of the checks].
  def check(id, checks)
    arguments = checks.flat_map do |check|
      rule = check.rule
      [ rule.algorithm, check.limit, rule.window_ms, check.capacity, rule.cost, [ rule.lease, rule.cost ].max, rule.shadow ? 1 : 0 ]
    end
    allowed, *values = run(checks.map(&:key), [ id, *arguments ])
    [ allowed == 1, values.each_slice(5).map { |ok, *rest| Result.new(ok == 1, *rest) } ]
  end

  def release(id, keys)
    @redis.pipelined { |pipeline| keys.each { |key| pipeline.call("ZREM", key, id) } }
  end

  private

  def run(keys, arguments)
    @redis.with do |connection|
      begin
        decide(connection, keys, arguments)
      rescue RedisClient::TimeoutError, RedisClient::CannotConnectError
        raise # it is away; asking twice would only wait twice
      rescue RedisClient::ConnectionError
        # Redis was restarted while this connection lay in the pool. Each of them
        # would let one request through unchecked. At worst this counts twice.
        decide(connection, keys, arguments)
      end
    end
  end

  def decide(connection, keys, arguments)
    connection.call("EVALSHA", SHA, keys.size, *keys, *arguments)
  rescue RedisClient::NoScriptError # a new Redis, or it was restarted
    connection.call("EVAL", SCRIPT, keys.size, *keys, *arguments)
  end
end
