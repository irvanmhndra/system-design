# When Redis is away, every request would wait for its timeout, only to learn what
# the one before it learned. After a few failures in a row nobody asks for a
# second; then one request tries, and the others wait for its result.
class Breaker
  class Open < StandardError; end

  def initialize
    @lock = Mutex.new
    @failures = 0
    @open_until = nil
  end

  def open? = !@open_until.nil?

  def call
    @lock.synchronize do
      if @open_until
        raise Open if Limits.now < @open_until

        @open_until = Limits.now + Limits.settings.breaker_seconds # this one tries, the others go on without
      end
    end
    begin
      result = yield
    rescue RedisClient::Error
      @lock.synchronize { @open_until = Limits.now + Limits.settings.breaker_seconds if (@failures += 1) >= Limits.settings.breaker_failures }
      raise
    end
    @lock.synchronize do
      @failures = 0
      @open_until = nil
    end if @failures.positive?
    result
  end
end
