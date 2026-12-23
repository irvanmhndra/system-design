# Views are counted in Redis and moved to Postgres every few seconds: a popular
# video gets thousands of views a second, and that many updates of one row
# would make it the bottleneck.
#
# Moving counts between two stores usually loses some or counts some twice.
# Here a count is first renamed to a "flushing" key with a batch id, and the
# batch id is stored with the update in Postgres. A crash at any point leaves a
# flushing key that is applied again later, and the batch id makes the second
# apply a no-op.
module ViewCounter
  # One view per session and video per hour (VIEW_DEDUP_SECONDS).
  RECORD = RedisScript.new(<<~LUA)
    if redis.call('SET', KEYS[1], '1', 'NX', 'EX', ARGV[1]) then
      redis.call('INCR', KEYS[2])
      redis.call('SADD', KEYS[3], ARGV[2])
      return 1
    end
    return 0
  LUA

  CLAIM = RedisScript.new(<<~LUA)
    local n = redis.call('GET', KEYS[1])
    if not n then return 0 end
    redis.call('SET', KEYS[2], n)
    redis.call('DEL', KEYS[1])
    return tonumber(n)
  LUA

  module_function

  def key(*parts) = "#{Media.settings.prefix}views:#{parts.join(':')}"
  def dirty = key("dirty")

  def record(video, session_id)
    RECORD.call([ key("seen", video.id, session_id), key("pending", video.id), dirty ], [ Media.settings.view_dedup_seconds, video.id ]) == 1
  end

  # Moves every pending count to Postgres. Several workers may do this at once.
  def flush
    recover
    cursor = "0"
    loop do
      cursor, ids = Media.redis.call("SSCAN", dirty, cursor, "COUNT", 500)
      ids.each do |id|
        # A view after this SREM adds the id again; its count is picked up now or next time.
        Media.redis.call("SREM", dirty, id)
        batch = SecureRandom.uuid
        views = CLAIM.call([ key("pending", id), key("flushing", id, batch) ], [])
        apply(id.to_i, batch, views) if views.positive?
      end
      break if cursor == "0"
    end
  end

  # Flushing keys whose apply didn't finish (a crash, or another worker's batch
  # in progress: applying it twice is harmless).
  def recover
    cursor = "0"
    loop do
      cursor, keys = Media.redis.call("SCAN", cursor, "MATCH", key("flushing", "*"), "COUNT", 500)
      keys.each do |flushing|
        id, batch = flushing.split(":").last(2)
        views = Media.redis.call("GET", flushing)
        views ? apply(id.to_i, batch, views.to_i) : nil
      end
      break if cursor == "0"
    end
  end

  def apply(video_id, batch, views)
    ActiveRecord::Base.transaction do
      first = ViewFlush.insert_all([ { batch_id: batch, video_id:, views: } ], unique_by: :batch_id, returning: %w[batch_id]).rows.any?
      Video.where(id: video_id).update_all([ "view_count = view_count + ?", views ]) if first
    end
    Media.redis.call("DEL", key("flushing", video_id, batch))
  end

  # A batch can only come back while its flushing key exists: minutes at most.
  def prune = ViewFlush.where(created_at: ...1.day.ago).delete_all
end
