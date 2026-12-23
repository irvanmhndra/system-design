namespace :clicks do
  desc "Count again from the archive and compare: bin/rails 'clicks:reconcile[2026-12-23T10:00Z,2026-12-23T11:00Z]' (FIX=1 corrects)"
  task(:reconcile, %i[from to] => :environment) do |_, args|
    from = Pipeline.ms(Time.iso8601(args.fetch(:from)))
    to = args[:to] ? Pipeline.ms(Time.iso8601(args[:to])) : Pipeline.final_until_ms
    result = Reconcile.call(from_ms: from, to_ms: to, fix: ENV["FIX"] == "1")
    puts JSON.pretty_generate(result.slice(:from_time, :to_time, :differences, :clicks_moved, :fixed, :details))
  end
end

namespace :demo do
  desc "Create an advertiser with five ads and print its API key: bin/rails 'demo:advertiser[Acme]'"
  task(:advertiser, [ :name ] => :environment) do |_, args|
    abort "development only" if Rails.env.production?

    Checkpoint.ensure_all!
    advertiser, key = Advertiser.create_with_key!(name: args.fetch(:name, "Acme"))
    ads = Array.new(Integer(ENV.fetch("ADS", 5))) { |i| advertiser.ads.create!(name: "#{advertiser.name} ad #{i + 1}") }
    puts JSON.generate(key:, ads: ads.map(&:id))
  end

  # Only for databases whose name ends in _demo: script/demo.rb starts from nothing.
  task reset: :environment do
    database = ActiveRecord::Base.connection_db_config.database
    abort "refusing to reset #{database}" unless database.end_with?("_demo")

    ActiveRecord::Base.connection.execute("TRUNCATE ad_clicks, ads, advertisers, checkpoints, reconciliations RESTART IDENTITY CASCADE")
    cursor = "0"
    loop do
      cursor, keys = Pipeline.redis.call("SCAN", cursor, "MATCH", "#{Pipeline.settings.prefix}*", "COUNT", 1000)
      Pipeline.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Pipeline.settings.archive_dir)
  end
end
