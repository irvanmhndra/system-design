# Moves click counts from Redis into Postgres (config/recurring.yml: every minute).
#
# RENAME is atomic: new clicks immediately start a fresh hash while we flush
# the renamed snapshot, so nothing is lost or counted twice under normal
# operation. If the job crashes after RENAME, the "flushing" key is still
# there and the next run picks it up. (A crash after the upsert but before
# DEL would re-count that batch: at-least-once — fine for analytics, not for money.)
class FlushClicksJob < ApplicationJob
  def perform
    redis = RedisStore.client
    redis.scan_each(match: "clicks:????-??-??").to_a.each do |key|
      redis.rename(key, "#{key}:flushing:#{SecureRandom.hex(4)}")
    rescue Redis::CommandError
      next # key vanished between SCAN and RENAME
    end

    redis.scan_each(match: "clicks:*:flushing:*").to_a.each do |snapshot|
      day = snapshot.split(":")[1]
      rows = redis.hgetall(snapshot).map { |code, n| { code:, day:, clicks: n.to_i } }
      if rows.any?
        DailyClick.upsert_all(rows, unique_by: %i[code day],
                                    on_duplicate: Arel.sql("clicks = daily_clicks.clicks + EXCLUDED.clicks"))
      end
      redis.del(snapshot)
    end
  end
end
