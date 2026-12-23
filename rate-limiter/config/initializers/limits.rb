# Settings from the environment. to_prepare: again after development reloads the code.
Rails.application.config.to_prepare do
  Limits.settings = Limits::Settings.new(
    redis_url: ENV.fetch("REDIS_URL", "redis://localhost:6379/1"),
    # Redis answers in well under a millisecond. When it doesn't, waiting won't help.
    redis_timeout: Float(ENV.fetch("REDIS_TIMEOUT", 0.05)),
    prefix: ENV.fetch("REDIS_PREFIX") { "rate-limiter:#{Rails.env}:" },
    rules_file: ENV.fetch("RULES_FILE") { Rails.root.join("config/limits.yml").to_s },
    reload_seconds: Float(ENV.fetch("RELOAD_SECONDS", 1)),
    instances: Integer(ENV.fetch("INSTANCES", 1)), # processes that share the limits; for when Redis is away
    breaker_failures: Integer(ENV.fetch("BREAKER_FAILURES", 3)),
    breaker_seconds: Float(ENV.fetch("BREAKER_SECONDS", 1)),
    lease_seconds: Float(ENV.fetch("LEASE_SECONDS", 1)),
    memory: Integer(ENV.fetch("MEMORY_ENTRIES", 10_000))
  )
  Limiter.reset
end
