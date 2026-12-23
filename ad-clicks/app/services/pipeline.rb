# The click log: one Redis stream per partition. A click's partition comes from
# its id, so a retry always lands where the first try did, and no partition gets
# more than its share when one ad is suddenly popular.
module Pipeline
  Settings = Struct.new(:partitions, :window_ms, :lateness_ms, :lease_seconds, :dedup_seconds, :max_backlog, :batch,
                        :redis_url, :prefix, :archive_dir, keyword_init: true)

  class << self
    attr_accessor :settings
    attr_writer :clock # for specs

    def redis
      @redis ||= RedisClient.config(url: settings.redis_url).new_pool(size: Integer(ENV.fetch("REDIS_POOL", 40)), timeout: 2)
    end

    def partition_for(click_id) = Zlib.crc32(click_id) % settings.partitions

    # The {p3} part keeps a partition's keys together on one Redis Cluster node,
    # so that one script may touch all of them.
    def stream(partition) = "#{settings.prefix}{p#{partition}}:clicks"
    def seen(partition, click_id) = "#{settings.prefix}{p#{partition}}:seen:#{click_id}"

    # Stream ids look like "1766481234567-3": milliseconds, then a counter.
    def id_parts(id) = id.split("-", 2).map(&:to_i)
    def id_ms(id) = id_parts(id).first
    def after?(id, other) = (id_parts(id) <=> id_parts(other)) > 0

    def now_ms = @clock ? @clock.call : ms(Time.now)
    def ms(time) = (time.to_r * 1000).floor
    def time(ms) = Time.at(Rational(ms, 1000)).utc
    def window_start(ms) = ms - (ms % settings.window_ms)

    # Windows that end at or before this moment won't change any more, as far as
    # the stream knows. The slowest partition decides.
    def final_until_ms = Checkpoint.where(consumer: "aggregator").minimum(:watermark_ms) || 0
  end
end
