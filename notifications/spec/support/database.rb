RSpec.configure do |config|
  config.before { Sidekiq.redis { |redis| redis.call("FLUSHDB") } } # test-only Redis database
  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE clients, users, templates, campaigns, fake_provider_messages RESTART IDENTITY CASCADE")
  end
end
