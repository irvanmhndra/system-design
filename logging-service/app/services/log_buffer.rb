# The buffer between "accept a log" and "store a log": a Redis Stream read by
# a consumer group. It is a small Kafka:
#
#   XADD                append (ingest)
#   XREADGROUP ... >    a consumer takes new entries; they become "pending"
#   XACK + XDEL         done: stored in Postgres
#   XAUTOCLAIM          entries pending too long (their consumer crashed) are
#                       taken over by another consumer -> nothing is lost
#
# Delivery is at-least-once, so the database de-duplicates on event_id.
module LogBuffer
  STREAM = "logs:stream"
  GROUP = "flushers"
  MAX_BACKLOG = Integer(ENV.fetch("LOG_MAX_BACKLOG", 500_000)) # beyond this, ingest says 503 (backpressure)
  CLAIM_AFTER_MS = 60_000

  module_function

  def push(entries)
    redis.pipelined { |r| entries.each { r.xadd(STREAM, { "e" => it.to_json }) } }
  end

  def backlog = redis.xlen(STREAM)
  def full? = backlog >= MAX_BACKLOG

  # Yields batches of [stream_id, entry] to the block; acks them after the
  # block returns. If the block raises, nothing is acked and the batch will be
  # retried (by us next run, or claimed by another consumer).
  def consume(consumer:, count: 1_000)
    ensure_group
    loop do
      batch = claim_stale(consumer, count)
      batch = redis.xreadgroup(GROUP, consumer, STREAM, ">", count:)&.fetch(STREAM, []) || [] if batch.empty?
      break if batch.empty?

      yield(batch.map { |id, fields| [ id, JSON.parse(fields.fetch("e")) ] })
      ids = batch.map(&:first)
      redis.multi do |m|
        m.xack(STREAM, GROUP, ids)
        m.xdel(STREAM, ids) # keep XLEN == backlog
      end
    end
  end

  def claim_stale(consumer, count)
    _next, entries = redis.xautoclaim(STREAM, GROUP, consumer, CLAIM_AFTER_MS, "0-0", count:).values_at("next", "entries")
    Array(entries).compact
  end

  def ensure_group
    redis.xgroup(:create, STREAM, GROUP, "0", mkstream: true)
  rescue Redis::CommandError => e
    raise unless e.message.include?("BUSYGROUP") # already exists
  end

  def redis = RedisStore.client
end
