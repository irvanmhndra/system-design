require "rails_helper"

RSpec.describe Limiter do
  # Another API process, with its own memory.
  def processes(count) = Array.new(count) { described_class.new }

  %w[fixed_window sliding_log sliding_window token_bucket].each do |algorithm|
    it "lets exactly the limit through when many processes ask at once: #{algorithm}" do
      rules({ algorithm:, limit: 50, per: "1h" })
      others = processes(3)
      results = race(12) { |i| Array.new(20) { others[i % 3].call(facts).allowed? } }.flatten
      expect(results.count(true)).to eq(50)
    end
  end

  it "keeps callers apart, and gives plans their own numbers" do
    rules({ algorithm: "token_bucket", limit: 2, plans: { "pro" => { "limit" => 5 } } })
    expect([ allowed(9, "ann"), allowed(9, "bob"), Array.new(9) { try("eve", plan: "pro") }.count(&:allowed?) ]).to eq([ 2, 2, 5 ])
  end

  it "uses up nothing when another rule refuses" do
    rules({ algorithm: "token_bucket", limit: 100 }, { algorithm: "sliding_log", limit: 3 }, { algorithm: "fixed_window", limit: 100 })
    allowed(20)
    described_class.reset # nothing from memory
    allowed(20)
    rules({ algorithm: "token_bucket", limit: 100 }, { algorithm: "sliding_log", limit: 4 }, { algorithm: "fixed_window", limit: 100 })
    decision = try
    expect([ decision.allowed?, decision.rule.name, decision.remaining ]).to eq([ true, "r1", 0 ])
    rules({ algorithm: "token_bucket", limit: 100 })
    expect(try.remaining).to eq(95)
  end

  it "names the rule that takes longest" do
    rules({ algorithm: "fixed_window", limit: 1, per: "1m" }, { algorithm: "sliding_log", limit: 1, per: "1h" })
    try
    expect(try).to have_attributes(reason: :limited, rule: have_attributes(name: "r1"), retry_ms: be_within(2000).of(3_600_000))
  end

  it "doesn't ask Redis about somebody who has to wait" do
    rules({ algorithm: "sliding_log", limit: 2, per: "300ms" })
    allowed(1000)
    expect(limiter.counts).to include("redis" => 3, "refused_from_memory" => 997)
    sleep 0.32
    expect(allowed(5)).to eq(2)
  end

  it "forgets what it knows when the numbers change" do
    rules({ algorithm: "sliding_log", limit: 2 })
    expect(allowed(5)).to eq(2)
    rules({ algorithm: "sliding_log", limit: 3 })
    expect(allowed(5)).to eq(1)
  end

  it "remembers only so many callers" do
    Limits.settings.memory = 50
    described_class.reset
    rules({ algorithm: "sliding_log", limit: 1 })
    200.times { |i| 2.times { try("caller #{i}") } }
    expect(limiter.instance_variable_get(:@refused).size).to eq(50)
  end

  it "tries a new rule without refusing anybody" do
    rules({ algorithm: "sliding_log", limit: 2, shadow: true }, { algorithm: "sliding_log", limit: 5 })
    expect(allowed(9)).to eq(5)
    expect(limiter.counts).to include("r0.would_refuse" => 4, "r0.allowed" => 5)
    expect(try.rule.name).to eq("r1")
  end

  describe "at the same time" do
    before { rules({ algorithm: "concurrency", limit: 2, per: "300ms" }) }

    it "lets so many run, and the next when one is done" do
      running = [ try, try ]
      expect(try).to have_attributes(reason: :limited, retry_ms: 1000)
      running.first.release.call
      expect([ try.allowed?, try.allowed? ]).to eq([ true, false ])
    end

    it "frees the places of a process that died" do
      2.times { try }
      expect(try.allowed?).to be(false)
      sleep 0.32
      expect(try.allowed?).to be(true)
    end

    it "frees them also while others go on" do
      try
      sleep 0.2
      try
      sleep 0.12
      expect([ try.allowed?, try.allowed? ]).to eq([ true, false ])
    end
  end

  it "lets one request find out whether Redis is back, not all" do
    Limits.settings.breaker_seconds = 0.1
    breaker = Breaker.new
    3.times { breaker.call { raise RedisClient::ConnectionError } rescue nil }
    sleep 0.11
    asked = Queue.new
    race(6) { breaker.call { (asked << true) && sleep(0.05) } rescue nil }
    expect(asked.size).to eq(1)
  end

  it "forgets first who wasn't seen for longest" do
    memory = Memory.new(2)
    %i[a b a c].each { |key| memory.update(key) { 1 } }
    expect([ memory[:a], memory[:b], memory[:c] ]).to eq([ 1, nil, 1 ])
  end

  describe "with a lease" do
    before { rules({ algorithm: "token_bucket", limit: 100, per: "1h", lease: 10 }) }

    it "asks Redis once for ten requests, and never lets more through" do
      others = processes(3)
      results = race(6) { |i| Array.new(40) { others[i % 3].call(facts).allowed? } }.flatten
      expect(results.count(true)).to be_between(80, 100) # some tokens may be left in a process
      expect(results.count(true) + others.sum { |o| o.instance_variable_get(:@leases)[lease_key]&.first.to_i }).to eq(100)
      expect(others.sum { |o| o.counts["redis"] }).to be < 40
    end

    def lease_key = Rules.current.all.first.check(facts).memory_key

    it "takes the last ones when there aren't ten left" do
      rules({ algorithm: "token_bucket", limit: 95, per: "1h", lease: 10 })
      expect(allowed(150)).to eq(95)
    end

    it "gives a token back when another rule refuses" do
      rules({ algorithm: "token_bucket", limit: 100, per: "1h", lease: 10 }, { algorithm: "sliding_log", limit: 3 })
      5.times { try }
      limiter.instance_variable_set(:@refused, Memory.new(10))
      5.times { try }
      expect(limiter.instance_variable_get(:@leases)[lease_key].first).to eq(7)
    end

    it "loses what it didn't use in time" do
      Limits.settings.lease_seconds = 0.05
      try
      sleep 0.06
      try
      expect(redis.call("HGET", lease_key.split(":")[0..-3].join(":"), "tokens").to_f).to be_within(0.1).of(80)
    end
  end

  describe "without Redis" do
    before do
      Limits.settings.redis_url = "redis://127.0.0.1:1/0"
      Limits.settings.instances = 2
      described_class.reset
    end

    it "does what each rule says" do
      rules({ algorithm: "sliding_log", limit: 1 })
      expect(allowed(20)).to eq(20)
      rules({ algorithm: "sliding_log", limit: 1, without_redis: "deny" })
      expect(try).to have_attributes(reason: :unavailable, retry_ms: 1000)
      rules({ algorithm: "sliding_log", limit: 10, without_redis: "local" })
      expect(allowed(20)).to eq(5) # half of it: there are two of us
      expect(try).to have_attributes(reason: :limited, retry_ms: be_between(1, 2000))
    end

    it "uses up nothing of its own when another rule refuses" do
      rules({ algorithm: "sliding_log", limit: 20, without_redis: "local" }, { algorithm: "sliding_log", limit: 4, without_redis: "local" })
      expect(allowed(20)).to eq(2)
      rules({ algorithm: "sliding_log", limit: 20, without_redis: "local" })
      expect(allowed(20)).to eq(8)
    end
  end

  it "stops waiting for a Redis that doesn't answer, and comes back when it does" do
    frozen = TCPServer.new("127.0.0.1", 0) # takes connections, never says a word
    Limits.settings.redis_timeout = 0.05
    Limits.settings.breaker_seconds = 0.2
    good = Limits.settings.redis_url
    Limits.settings.redis_url = "redis://127.0.0.1:#{frozen.addr[1]}/0"
    described_class.reset
    rules({ algorithm: "sliding_log", limit: 5 })
    started = Limits.now
    expect(allowed(200)).to eq(200)
    expect(Limits.now - started).to be < 0.8 # three timeouts and a few tries, not 200
    expect(limiter.breaker).to be_open

    Limits.settings.redis_url = good
    limiter.instance_variable_set(:@store, RedisStore.new)
    sleep 0.21
    expect(allowed(20)).to eq(5)
    expect(limiter.breaker).not_to be_open
    frozen.close
  end

  it "isn't fooled by connections that Redis closed while nobody used them" do
    rules({ algorithm: "sliding_log", limit: 5 })
    try
    id = redis.with { |connection| connection.call("CLIENT", "ID") }
    other = RedisClient.new(url: Limits.settings.redis_url)
    other.call("CLIENT", "KILL", "ID", id)
    other.close
    expect(try.remaining).to eq(3)
    expect(limiter.counts).not_to include("redis_failed")
  end

  it "loads the script again after Redis has forgotten it" do
    rules({ algorithm: "sliding_log", limit: 5 })
    try
    stub_const("RedisStore::SHA", "0" * 40)
    expect(try.remaining).to eq(3)
  end
end
