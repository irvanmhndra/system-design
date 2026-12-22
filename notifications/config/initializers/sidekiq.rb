require "sidekiq/api" # Sidekiq::Queue#size, for backpressure in DispatchJob


# Redis holds the work queues, the rate limits and the circuit breakers. All of
# it can be lost: what still has to be sent is in Postgres (see DispatchJob).
redis = { url: ENV.fetch("REDIS_URL") { "redis://localhost:6379/#{Rails.env.test? ? 13 : 5}" } }

Sidekiq.configure_client { |config| config.redis = redis }
Sidekiq.configure_server { |config| config.redis = redis }

Sidekiq::Cron.configure do |config|
  config.cron_schedule_file = Rails.root.join("config/schedule.yml").to_s
  config.cron_poll_interval = 5 # check the schedule every 5 seconds, not the default 30
end
