module LimitHelpers
  # Stands in for a request.
  Facts = Struct.new(:who, :plan, :action, keyword_init: true) do
    def by_caller = who
    def by_ip = who
    def by_account = who
    def by_everyone = "everyone"
  end

  def facts(who = "ann", plan: nil) = Facts.new(who:, plan:, action: "x#y")

  # Rules for x#y, written to a file as people do.
  def rules(*list, callers: {})
    @file ||= File.join(Dir.mktmpdir, "limits.yml")
    list = list.each_with_index.map { |rule, i| { "name" => "r#{i}", "for" => "x#y", "by" => "caller", "per" => "10s" }.merge(rule.transform_keys(&:to_s)) }
    File.write(@file, { "rules" => list, "callers" => callers }.to_yaml)
    Limits.settings.rules_file = @file
    Rules.reset
  end

  def limiter = Limiter.instance
  def try(who = "ann", **options) = limiter.call(facts(who, **options))
  def allowed(count, who = "ann") = Array.new(count) { try(who) }.count(&:allowed?)
  def redis = limiter.store.redis

  # Redis's clock, in ms, set by hand.
  def at(ms)
    unless @clock
      @clock = "#{Limits.settings.prefix}clock"
      script = RedisStore::SCRIPT.sub("redis.call('TIME')", "{ redis.call('GET', '#{@clock}'), 0 }")
      stub_const("RedisStore::SCRIPT", script)
      stub_const("RedisStore::SHA", Digest::SHA1.hexdigest(script))
    end
    redis.call("SET", @clock, (ms / 1000.0).to_s)
  end

  # N threads released at the same moment.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) { |i| Thread.new { (ready << true) && go.pop && yield(i) } }
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure do |config|
  config.include LimitHelpers
  defaults = nil
  config.before(:suite) do
    defaults = Limits.settings.dup
    defaults.prefix = "rate-limiter:test:#{Process.pid}:"
    defaults.reload_seconds = 0
    defaults.redis_timeout = 0.5 # a busy test machine isn't what is tested
  end
  config.before do
    Limits.settings = defaults.dup
    Rules.reset
    Limiter.reset
  end
  config.after do
    redis = RedisClient.new(url: defaults.redis_url)
    redis.scan(match: "#{defaults.prefix}*", count: 1000).to_a.each_slice(500) { |keys| redis.call("DEL", *keys) }
    redis.close
  end
end
