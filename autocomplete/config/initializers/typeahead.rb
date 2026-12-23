# Settings shared by the API, the shard nodes and the pipeline. They come from
# the environment so that the demo and the specs can make everything faster.
# to_prepare, not after_initialize: it runs again after development reloads the code.
Rails.application.config.to_prepare do
  database = ActiveRecord::Base.connection_db_config.database
  Typeahead.settings = Typeahead::Settings.new(
    snapshot_dir: ENV.fetch("SNAPSHOT_DIR") { Rails.root.join("storage", database).to_s },
    shards: Integer(ENV.fetch("SHARDS", 3)),
    top: Integer(ENV.fetch("TOP", 15)),
    max_phrases: Integer(ENV.fetch("MAX_PHRASES", 1_000_000)),
    min_count: Integer(ENV.fetch("MIN_COUNT", 3)),
    half_life_hours: Float(ENV.fetch("HALF_LIFE_HOURS", 72)),
    keep_days: Integer(ENV.fetch("KEEP_DAYS", 30)),
    keep_snapshots: Integer(ENV.fetch("KEEP_SNAPSHOTS", 5)),
    build_seconds: Float(ENV.fetch("BUILD_SECONDS", 60)),
    min_size_ratio: Float(ENV.fetch("MIN_SIZE_RATIO", 0.5)),
    load_seconds: Float(ENV.fetch("LOAD_SECONDS", 30)),
    node_ttl: Float(ENV.fetch("NODE_TTL", 5)),
    refresh_seconds: Float(ENV.fetch("REFRESH_SECONDS", 0.5)),
    hedge_ms: Float(ENV.fetch("HEDGE_MS", 15)),
    timeout_ms: Float(ENV.fetch("TIMEOUT_MS", 150)),
    cache_entries: Integer(ENV.fetch("CACHE_ENTRIES", 20_000)),
    dedup_seconds: Integer(ENV.fetch("DEDUP_SECONDS", 3600)),
    redis_url: ENV.fetch("REDIS_URL", "redis://localhost:6379/1"),
    prefix: "#{database}:",
    # No default in production: without ADMIN_TOKEN the admin API refuses everybody.
    admin_token: ENV["ADMIN_TOKEN"].presence || ("dev-admin-token" unless Rails.env.production?)
  )
end
