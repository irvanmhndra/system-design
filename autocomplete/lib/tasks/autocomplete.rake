namespace :autocomplete do
  # Only for databases whose name ends in _demo: script/demo.rb starts from nothing.
  task :reset, [ :phrases ] => :environment do |_, args|
    database = ActiveRecord::Base.connection_db_config.database
    abort "refusing to reset #{database}" unless database.end_with?("_demo")

    ActiveRecord::Base.connection.execute("TRUNCATE phrases, phrase_counts, count_batches, blocked_terms, serving, nodes, snapshots RESTART IDENTITY CASCADE")
    cursor = "0"
    loop do
      cursor, keys = Typeahead.redis.call("SCAN", cursor, "MATCH", "#{Typeahead.settings.prefix}*", "COUNT", 1000)
      Typeahead.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Typeahead.settings.snapshot_dir)
    SearchLog.add(SecureRandom.uuid, Time.now.utc.beginning_of_hour, Corpus.new(Integer(args.fetch(:phrases))).counts.map { |phrase, count| [ phrase, count, count ] })
  end
end
