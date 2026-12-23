# One rule from config/limits.yml, checked when it is read: a typo has to be an
# error there, not a limit that silently doesn't exist.
class Rule
  class Invalid < StandardError; end

  ALGORITHMS = %w[token_bucket sliding_window sliding_log fixed_window concurrency].freeze
  BY = %w[caller ip account everyone].freeze
  WITHOUT_REDIS = %w[allow deny local].freeze
  KNOWN = %w[name for by algorithm limit per burst cost plans without_redis shadow lease].freeze
  SECONDS = { "ms" => 0.001, "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

  # What a rule means for one request. capacity: how many at once at most.
  Check = Data.define(:rule, :key, :limit, :capacity) do
    # Changes with the numbers, so that a new limit isn't answered from memory of the old one.
    def memory_key = "#{key}:#{limit}:#{capacity}"
  end

  attr_reader :name, :actions, :by, :algorithm, :limit, :window_ms, :cost, :without_redis, :shadow, :lease

  def initialize(data)
    @name = data["name"]
    invalid!("needs a name of a-z, 0-9 and -") unless @name.is_a?(String) && @name.match?(/\A[a-z0-9-]{1,50}\z/)
    unknown = data.keys - KNOWN
    invalid!("doesn't know #{unknown.join(', ')}") if unknown.any?

    @actions = Array(data["for"]).map(&:to_s)
    invalid!("needs for") if @actions.empty?
    @by = one_of(data, "by", BY)
    @algorithm = one_of(data, "algorithm", ALGORITHMS)
    @limit = whole(data, "limit")
    @window_ms = duration(data["per"])
    @burst = whole(data, "burst", @limit)
    @cost = whole(data, "cost", 1)
    @lease = whole(data, "lease", 1)
    @without_redis = one_of(data, "without_redis", WITHOUT_REDIS, "allow")
    @shadow = data.fetch("shadow", false) == true
    @plans = (data["plans"] || {}).transform_values { |plan| { limit: whole(plan, "limit", @limit), burst: whole(plan, "burst", plan["limit"] || @burst) } }
    invalid!("burst and lease only work with token_bucket") if @algorithm != "token_bucket" && (data.key?("burst") || data.key?("lease"))
    invalid!("concurrency can't have a cost") if @algorithm == "concurrency" && @cost > 1
    invalid!("the cost is more than the limit: nothing would ever get through") if ([ capacity(nil) ] + @plans.keys.map { |plan| capacity(plan) }).min < @cost
  end

  def for?(action) = @actions.include?("*") || @actions.include?(action)

  # nil when the request has nothing to count by (a login without an email).
  def check(request)
    who = request.public_send(:"by_#{@by}") or return
    # A digest: keys stay short, and emails don't lie around in Redis. Another
    # algorithm or window keeps other numbers, so it gets another key.
    key = "#{Limits.settings.prefix}#{@name}:#{@algorithm}:#{@window_ms}:#{Digest::SHA256.hexdigest(who)[0, 24]}"
    plan = @plans[request.plan]
    Check.new(rule: self, key:, limit: plan ? plan[:limit] : @limit, capacity: capacity(request.plan))
  end

  def as_public
    { name:, for: actions, by:, algorithm:, limit:, per_seconds: window_ms / 1000.0, cost:, burst: algorithm == "token_bucket" ? @burst : nil, without_redis:, shadow:, lease:, plans: @plans }
  end

  private

  def capacity(plan)
    numbers = @plans[plan] || { limit: @limit, burst: @burst }
    @algorithm == "token_bucket" ? numbers[:burst] : numbers[:limit]
  end

  def one_of(data, field, values, default = nil)
    value = data.fetch(field, default)
    values.include?(value) ? value : invalid!("#{field} must be one of #{values.join(', ')}")
  end

  def whole(data, field, default = nil)
    value = data.fetch(field, default)
    value.is_a?(Integer) && value.between?(1, 1_000_000_000) ? value : invalid!("#{field} must be a whole number above 0")
  end

  def duration(text)
    number, unit = text.to_s.match(/\A(\d{1,6})(ms|s|m|h|d)\z/)&.captures
    ms = number && (number.to_i * SECONDS[unit] * 1000).round
    ms&.positive? ? ms : invalid!("per must look like 10s, 1m or 1h")
  end

  def invalid!(message) = raise(Invalid, "rule #{@name.inspect} #{message}")
end
