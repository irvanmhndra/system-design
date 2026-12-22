RSpec.configure do |config|
  config.before { Sidekiq.redis { |redis| redis.call("FLUSHDB") } } # test-only Redis database
  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE users, events, fake_charges RESTART IDENTITY CASCADE")
  end
end
