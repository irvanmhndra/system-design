# Redis holds the waiting room, the cached seat maps and the housekeeping jobs.
# Seats and money are only in Postgres: losing Redis costs people their place in
# line, never a ticket.
redis = { url: ENV.fetch("REDIS_URL") { "redis://localhost:6379/#{Rails.env.test? ? 13 : 14}" } }

Sidekiq.configure_client { |config| config.redis = redis }
Sidekiq.configure_server { |config| config.redis = redis }

Sidekiq::Cron.configure do |config|
  config.cron_schedule_file = Rails.root.join("config/schedule.yml").to_s
end
