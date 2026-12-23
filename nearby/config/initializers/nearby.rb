# Settings from the environment. to_prepare: again after development reloads the code.
Rails.application.config.to_prepare do
  Nearby.settings = Nearby::Settings.new(
    redis_url: ENV.fetch("REDIS_URL", "redis://localhost:6379/1"),
    # One name for each database, so that a test never sees development's drivers.
    prefix: ENV.fetch("REDIS_PREFIX") { "nearby:#{ActiveRecord::Base.connection_db_config.database}:" },
    fresh_seconds: Float(ENV.fetch("FRESH_SECONDS", 15)), # a phone sends every 4 s; after this it is gone
    offer_seconds: Float(ENV.fetch("OFFER_SECONDS", 10)),
    search_seconds: Float(ENV.fetch("SEARCH_SECONDS", 120)),
    tick_seconds: Float(ENV.fetch("TICK_SECONDS", 1)),
    # The simulated city and the page that shows all of it. Never in production.
    demo: ENV.fetch("DEMO", Rails.env.production? ? "0" : "1") == "1"
  )
end
