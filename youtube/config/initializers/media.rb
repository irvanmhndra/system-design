# Settings shared by the API and the workers. They come from the environment so
# that the demo and the specs can make everything smaller and faster.
# to_prepare, not after_initialize: it runs again after development reloads the code.
Rails.application.config.to_prepare do
  database = ActiveRecord::Base.connection_db_config.database
  only = ENV["RENDITIONS"]&.split(",")
  Media.settings = Media::Settings.new(
    storage_dir: ENV.fetch("STORAGE_DIR") { Rails.root.join("storage", database).to_s },
    segment_seconds: Integer(ENV.fetch("SEGMENT_SECONDS", 4)),
    renditions: only ? Media::RENDITIONS.select { |r| only.include?(r.name) } : Media::RENDITIONS,
    chunk_bytes: Integer(ENV.fetch("CHUNK_BYTES", 8 * 1024 * 1024)),
    max_upload_bytes: Integer(ENV.fetch("MAX_UPLOAD_BYTES", 2 * 1024**3)),
    max_duration_seconds: Integer(ENV.fetch("MAX_DURATION_SECONDS", 2 * 3600)),
    lease_seconds: Integer(ENV.fetch("TASK_LEASE_SECONDS", 30)),
    max_attempts: Integer(ENV.fetch("TASK_ATTEMPTS", 3)),
    retry_seconds: Float(ENV.fetch("TASK_RETRY_SECONDS", 2)),
    url_seconds: Integer(ENV.fetch("MEDIA_URL_SECONDS", 3600)),
    preset: ENV.fetch("FFMPEG_PRESET", "veryfast"),
    redis_url: ENV.fetch("REDIS_URL", "redis://localhost:6379/1"),
    prefix: "#{database}:",
    view_dedup_seconds: Integer(ENV.fetch("VIEW_DEDUP_SECONDS", 3600))
  )
end
