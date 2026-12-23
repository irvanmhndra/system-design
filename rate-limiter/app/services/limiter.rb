# May this request go on? Asks as little as possible of Redis:
#
#   1. We know that this caller has to wait until 12:00:05. No need to ask.
#   2. We have tokens left that we took in advance (a lease).
#   3. Everything else goes to Redis, all rules in one round trip.
#   4. Redis doesn't answer: each rule says what then.
class Limiter
  # reason: nil, :limited or :unavailable. rule: the one that refused, or the one
  # that is closest to refusing. Not one for everyone: how full we are is our business.
  Decision = Data.define(:reason, :rule, :limit, :remaining, :retry_ms, :reset_ms, :release) do
    def allowed? = reason.nil?
  end
  Result = RedisStore::Result
  FREE = Decision.new(reason: nil, rule: nil, limit: nil, remaining: nil, retry_ms: 0, reset_ms: 0, release: nil)

  class << self
    def instance = @instance ||= new
    def reset = @instance = nil
  end

  attr_reader :store, :breaker, :counts

  def initialize
    size = Limits.settings.memory
    @store = RedisStore.new
    @breaker = Breaker.new
    @refused = Memory.new(size) # until when
    @leases = Memory.new(size)  # [tokens, until when]
    @local = Memory.new(size)   # [tokens, at]: buckets for when Redis is away
    @counts = Hash.new(0)
    @lock = Mutex.new
  end

  def call(request)
    checks = Rules.current.for(request.action).filter_map { |rule| rule.check(request) }
    return FREE if checks.empty?

    if (wait = known_refusal(checks))
      return refuse(*wait)
    end

    leased = checks.select { |check| spend_lease(check) }
    asked = checks - leased
    id = SecureRandom.hex(8)
    allowed, results = asked.empty? ? [ true, [] ] : ask(id, asked)
    leased.each { |check| give_back(check) } unless allowed
    decide(id, allowed, asked, results, leased)
  end

  # What this process did, for the page and the demo.
  def note(what) = @lock.synchronize { @counts[what] += 1 }

  private

  # Exact, not a guess: until then the counters can only get fuller.
  def known_refusal(checks)
    checks.each do |check|
      next if check.rule.shadow

      left = @refused[check.memory_key]&.-(Limits.now)
      return [ check, (left * 1000).ceil, :memory ] if left&.positive?
    end
    nil
  end

  def ask(id, checks)
    note("redis")
    allowed, results = @breaker.call { @store.check(id, checks) }
    checks.zip(results) do |check, result|
      extra = result.taken - check.rule.cost
      keep_lease(check, extra) if extra.positive?
    end
    [ allowed, results ]
  rescue RedisClient::Error, Breaker::Open => e
    note("redis_failed")
    Rails.logger.warn("limits: without Redis: #{e.class}") unless e.is_a?(Breaker::Open)
    without_redis(checks)
  end

  def without_redis(checks)
    results = checks.map do |check|
      case check.rule.without_redis
      when "allow" then Result.new(ok: true, taken: 0, remaining: nil, retry_ms: 0, reset_ms: 0)
      when "deny" then Result.new(ok: false, taken: 0, remaining: nil, retry_ms: (Limits.settings.breaker_seconds * 1000).ceil, reset_ms: 0)
      else local_bucket(check)
      end
    end
    allowed = checks.zip(results).all? { |check, result| result.ok || check.rule.shadow }
    # As in the script: what is refused uses up nothing.
    checks.zip(results) { |check, result| @local.update(check.memory_key) { |tokens, at| [ tokens + result.taken, at ] } if result.taken.positive? } unless allowed
    [ allowed, results ]
  end

  # Every process counts for itself, with its share of the limit. Less exact (the
  # load balancer isn't perfectly fair), but nobody gets everything.
  def local_bucket(check)
    share = 1.0 / Limits.settings.instances
    capacity = [ check.capacity * share, check.rule.cost ].max
    rate = check.limit * share / check.rule.window_ms
    ok = false
    now = Limits.now * 1000
    tokens, = @local.update(check.memory_key) do |before, at|
      free = before ? [ capacity, before + (now - at) * rate ].min : capacity
      ok = free >= check.rule.cost
      [ ok ? free - check.rule.cost : free, now ]
    end
    Result.new(ok:, taken: ok ? check.rule.cost : 0, remaining: tokens.floor, retry_ms: ok ? 0 : ((check.rule.cost - tokens) / rate).ceil, reset_ms: ((capacity - tokens) / rate).ceil)
  end

  def spend_lease(check)
    return false if check.rule.lease == 1

    spent = false
    @leases.update(check.memory_key) do |tokens, until_when|
      next if tokens.nil? || Limits.now >= until_when # too old: these are lost, which errs on the safe side

      spent = tokens >= check.rule.cost
      [ spent ? tokens - check.rule.cost : tokens, until_when ]
    end
    spent
  end

  def keep_lease(check, tokens)
    @leases.update(check.memory_key) do |before, until_when|
      before = 0 if before.nil? || Limits.now >= until_when
      [ before + tokens, Limits.now + Limits.settings.lease_seconds ]
    end
  end

  def give_back(check) = @leases.update(check.memory_key) { |tokens, until_when| tokens && [ tokens + check.rule.cost, until_when ] }

  def decide(id, allowed, checks, results, leased)
    pairs = checks.zip(results)
    pairs.each do |check, result|
      next if result.ok

      if check.rule.shadow
        note("#{check.rule.name}.would_refuse")
        Rails.logger.info("limits: #{check.rule.name} would have refused this")
      end
    end
    unless allowed
      # The one to wait for longest: before that, trying again is useless.
      check, result = pairs.reject { |c, r| r.ok || c.rule.shadow }.max_by { |_, r| r.retry_ms }
      return unavailable(check, result) if result.remaining.nil?

      # A place can become free at any moment, so that isn't remembered.
      remember(check, result) unless check.rule.algorithm == "concurrency" || @breaker.open?
      return refuse(check, result.retry_ms, :redis)
    end

    (checks + leased).each { |check| note("#{check.rule.name}.allowed") }
    running = checks.select { |check| check.rule.algorithm == "concurrency" }.map(&:key)
    check, result = pairs.reject { |c, r| c.rule.shadow || c.rule.by == "everyone" || r.remaining.nil? }.min_by { |c, r| r.remaining.fdiv(c.capacity) }
    Decision.new(reason: nil, rule: check&.rule, limit: check&.capacity, remaining: result&.remaining, retry_ms: 0, reset_ms: result&.reset_ms || 0,
                 release: running.any? ? -> { give_place_back(id, running) } : nil)
  end

  def remember(check, result) = @refused.update(check.memory_key) { Limits.now + result.retry_ms / 1000.0 }

  def refuse(check, retry_ms, source)
    note("#{check.rule.name}.refused")
    note("refused_from_#{source}")
    Decision.new(reason: :limited, rule: check.rule, limit: check.capacity, remaining: 0, retry_ms:, reset_ms: retry_ms, release: nil)
  end

  def unavailable(check, result)
    note("#{check.rule.name}.unavailable")
    Decision.new(reason: :unavailable, rule: check.rule, limit: nil, remaining: nil, retry_ms: result.retry_ms, reset_ms: 0, release: nil)
  end

  # If this fails, the place is free again after the rule's time.
  def give_place_back(id, keys)
    @breaker.call { @store.release(id, keys) }
  rescue RedisClient::Error, Breaker::Open => e
    Rails.logger.warn("limits: a place wasn't given back: #{e.class}")
  end
end
