# The settings of the click pipeline. They're the same for every process (web,
# aggregator, archiver), so they come from the environment.
# to_prepare, not after_initialize: it runs again after development reloads the code.
Rails.application.config.to_prepare do
  Pipeline.settings = Pipeline::Settings.new(
    # Fixed for the life of the data: a click's partition depends on it.
    partitions: Integer(ENV.fetch("PARTITIONS", 8)),
    window_ms: Integer(ENV.fetch("WINDOW_SECONDS", 60)) * 1000,
    # How long after a click its window may still change, normally.
    lateness_ms: Integer(ENV.fetch("LATENESS_SECONDS", 15)) * 1000,
    lease_seconds: Integer(ENV.fetch("LEASE_SECONDS", 5)),
    # How long a click id is remembered, to recognize a retry.
    dedup_seconds: Integer(ENV.fetch("DEDUP_SECONDS", 86_400)),
    # Unprocessed clicks per partition before ingest says "later".
    max_backlog: Integer(ENV.fetch("MAX_BACKLOG", 200_000)),
    batch: 1000,
    redis_url: ENV.fetch("REDIS_URL", "redis://localhost:6379/1"),
    # Keys and files are named after the database, so that the test, demo and
    # development data never meet.
    prefix: ENV.fetch("AD_CLICKS_PREFIX") { "#{ActiveRecord::Base.connection_db_config.database}:" },
    archive_dir: ENV.fetch("ARCHIVE_DIR") { Rails.root.join("storage/archive", ActiveRecord::Base.connection_db_config.database).to_s }
  )
end
