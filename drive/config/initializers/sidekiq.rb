# Sidekiq only runs housekeeping here (see config/schedule.yml). Nothing a user
# waits for goes through Redis, so the API keeps working while Redis is down.
redis = { url: ENV.fetch("REDIS_URL") { "redis://localhost:6379/#{Rails.env.test? ? 13 : 10}" } }

Sidekiq.configure_client { |config| config.redis = redis }
Sidekiq.configure_server { |config| config.redis = redis }

Sidekiq::Cron.configure do |config|
  config.cron_schedule_file = Rails.root.join("config/schedule.yml").to_s
end
