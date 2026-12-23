require "rails_helper"

# check.lua against the simplest program that does the same: one that remembers
# every request.
RSpec.describe "Algorithms" do
  MODELS = {
    "fixed_window" => ->(log, now, limit, window, _) { limit - log.select { |t, _| t / window == now / window }.sum(&:last) },
    "sliding_log" => ->(log, now, limit, window, _) { limit - log.select { |t, _| t > now - window }.sum(&:last) },
    "sliding_window" => lambda { |log, now, limit, window, _|
      this = now / window
      before = log.select { |t, _| t / window == this - 1 }.sum(&:last)
      limit - log.select { |t, _| t / window == this }.sum(&:last) - before * (1 - Rational(now % window, window))
    },
    "token_bucket" => lambda { |log, now, limit, window, burst|
      tokens, at = burst.to_r, 0
      log.each { |t, cost| tokens, at = [ burst, tokens + Rational((t - at) * limit, window) ].min - cost, t }
      [ burst, tokens + Rational((now - at) * limit, window) ].min
    }
  }.freeze
  START = 1_700_000_000_000

  # Without the memory of refusals: here Redis has to answer.
  def forget = limiter.instance_variable_set(:@refused, Memory.new(10))

  MODELS.each do |algorithm, model|
    it "#{algorithm} decides like the model, for random requests" do
      seed = ENV.fetch("SEED", Random.new_seed).to_i
      random = Random.new(seed)
      6.times do |round|
        limit, cost, window = random.rand(3..12), random.rand(1..3), 10_000
        burst = algorithm == "token_bucket" ? random.rand(3..12) : nil
        rules({ algorithm:, limit:, cost:, burst: }.compact)
        log, now, jump = [], START + random.rand(window), nil
        80.times do
          now += jump || (random.rand < 0.5 ? random.rand(0..300) : random.rand(0..4000))
          jump = nil
          at(now)
          forget
          free = model.call(log, now, limit, window, burst || limit)
          decision = try("caller #{round}")
          expect(decision.allowed?).to eq(free >= cost), "seed #{seed}: #{algorithm} #{limit}/#{cost}/#{burst}, free #{free.to_f} at #{now - START}"
          log << [ now, cost ] if decision.allowed?
          expect(decision.remaining).to eq((free - cost).floor).or eq((free - cost + 1e-6).floor) if decision.allowed?
          next if decision.allowed?

          # Retry-After is the first moment that works.
          wait = decision.retry_ms
          expect(model.call(log, now + wait, limit, window, burst || limit)).to be >= cost - 0.001, "seed #{seed}: too early"
          expect(model.call(log, now + wait - 2, limit, window, burst || limit)).to be < cost, "seed #{seed}: could have been sooner" if wait > 2
          # Often go on at exactly that moment: there >= and > differ.
          jump = [ wait - 1, wait ].find { |ms| model.call(log, now + ms, limit, window, burst || limit) >= cost } if random.rand < 0.5
        end
      end
    end
  end

  it "shows what is wrong with fixed windows" do
    rules({ algorithm: "fixed_window", limit: 10 })
    window = START / 10_000 * 10_000
    at(window + 9_900)
    first = allowed(15)
    forget
    at(window + 10_100)
    expect([ first, allowed(15) ]).to eq([ 10, 10 ]) # 20 in 0.2 seconds

    %w[sliding_log sliding_window].each do |algorithm|
      rules({ algorithm:, limit: 10 })
      at(window + 9_900)
      allowed(15)
      forget
      at(window + 10_100)
      expect(allowed(15)).to eq(0), algorithm
    end
  end

  it "lets nobody keep their keys forever" do
    MODELS.each_key do |algorithm|
      rules({ algorithm:, limit: 5, per: "200ms" })
      try
      keys = redis.call("KEYS", "#{Limits.settings.prefix}r0:#{algorithm}*")
      expect(keys.size).to eq(1)
      expect(redis.call("PTTL", keys.first)).to be_between(1, 1200)
    end
  end
end
