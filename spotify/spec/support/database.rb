RSpec.configure do |config|
  config.after do
    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE discover_weekly, track_neighbors, recommendation_runs, statement_lines, plays, statements,
               tracks, artists, rights_holders, users RESTART IDENTITY CASCADE
    SQL
  end
end

RSpec.configure do |config|
  config.before(:suite) { ENV["AUDIO_DIR"] = Rails.root.join("tmp/audio-test").to_s }
  config.after do
    FileUtils.rm_rf(ENV.fetch("AUDIO_DIR"))
    ActiveRecord::Base.connection.execute(
      "TRUNCATE audio_files, offline_licenses, playlist_items, playlist_collaborators, playlists RESTART IDENTITY CASCADE"
    )
  end
end
