# Jobs live in Redis, outside the Postgres transaction. That's why events go
# through an outbox (see Events and OutboxRelayJob) instead of being pushed
# to Sidekiq directly.
redis = { url: ENV.fetch("REDIS_URL") { "redis://localhost:6379/#{Rails.env.test? ? 8 : 7}" } }

Sidekiq.configure_client { |config| config.redis = redis }
Sidekiq.configure_server { |config| config.redis = redis }

Sidekiq::Cron.configure do |config|
  config.cron_schedule_file = Rails.root.join("config/schedule.yml").to_s
  config.cron_poll_interval = 5 # check the schedule every 5 seconds, not the default 30
end
