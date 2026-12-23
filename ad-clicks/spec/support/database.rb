RSpec.configure do |config|
  config.before do
    Checkpoint.ensure_all!
    AdDirectory.reset!
  end

  config.after do
    Pipeline.clock = nil
    ActiveRecord::Base.connection.execute("TRUNCATE ad_clicks, ads, advertisers, checkpoints, reconciliations RESTART IDENTITY CASCADE")
    # Only this database's keys: the Redis database is shared with nobody, but be careful anyway.
    cursor = "0"
    loop do
      cursor, keys = Pipeline.redis.call("SCAN", cursor, "MATCH", "#{Pipeline.settings.prefix}*", "COUNT", 1000)
      Pipeline.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Pipeline.settings.archive_dir)
  end
end
