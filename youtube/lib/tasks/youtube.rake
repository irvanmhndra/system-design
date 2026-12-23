namespace :youtube do
  desc "Create a channel and print its token: bin/rails 'youtube:channel[Name]'"
  task(:channel, [ :name ] => :environment) do |_, args|
    abort "development only" if Rails.env.production?

    user, token = User.create_with_token!(name: args.fetch(:name, "Demo"))
    puts JSON.generate(id: user.id, token:)
  end

  # Only for databases whose name ends in _demo: script/demo.rb starts from nothing.
  task reset: :environment do
    database = ActiveRecord::Base.connection_db_config.database
    abort "refusing to reset #{database}" unless database.end_with?("_demo")

    ActiveRecord::Base.connection.execute("TRUNCATE users, uploads, videos, renditions, segments, tasks, task_edges, view_flushes RESTART IDENTITY CASCADE")
    cursor = "0"
    loop do
      cursor, keys = Media.redis.call("SCAN", cursor, "MATCH", "#{Media.settings.prefix}*", "COUNT", 1000)
      Media.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Media.settings.storage_dir)
  end
end
