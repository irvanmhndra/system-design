# Counting clicks without slowing redirects ("write-behind").
#
# A redirect only does HINCRBY on a Redis hash per day (microseconds). Every
# minute FlushClicksJob moves those counts into Postgres as one aggregated row
# per (code, day). One row per click would put a database write on the
# hottest path of the system.
module ClickCounter
  module_function

  def record(code, day = Date.current)
    key = "clicks:#{day.iso8601}"
    redis.multi do |tx|
      tx.hincrby(key, code, 1)
      tx.expire(key, 3.days.to_i)
    end
  end

  # Counts still in Redis (not flushed yet), for live stats.
  def pending(code)
    redis.scan_each(match: "clicks:*").each_with_object(Hash.new(0)) do |key, acc|
      n = redis.hget(key, code).to_i
      acc[key.split(":")[1]] += n if n.positive?
    end
  end

  def redis = RedisStore.client
end
