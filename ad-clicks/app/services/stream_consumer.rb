# Reads one partition of the log, from where it left off.
#
# The position lives in Postgres, not in Redis. Whatever the consumer does with a
# batch commits in the same transaction as the new position: after a crash it
# starts from the last commit, so every click is handled exactly once, even
# though it may be read twice.
#
# Only the owner of a partition may move its position. Ownership is a lease that
# runs out, so a dead worker's partitions are taken over. A worker that only
# seemed dead (it was frozen) finds out at its next commit: the owner changed, the
# update matches nothing, and the transaction is rolled back.
class StreamConsumer
  class Fenced < StandardError; end

  attr_reader :partition, :position

  def initialize(partition, owner:)
    @partition = partition
    @owner = owner
    @owned = false
  end

  def owned? = @owned

  def claim
    row = connection.exec_query(<<~SQL, "claim", [ @owner, lease, kind, partition ]).first
      UPDATE checkpoints SET owner = $1, lease_until = now() + make_interval(secs => $2), updated_at = now()
      WHERE consumer = $3 AND partition = $4 AND (owner IS NULL OR owner = $1 OR lease_until < now())
      RETURNING position, watermark_ms
    SQL
    return false unless row

    @owned = true
    @position = row["position"]
    @idle_at = nil
    loaded(row)
    true
  end

  # Handles what came after the position, or keeps the lease alive. Returns the
  # number of clicks handled.
  def step(block_ms: 200)
    entries = read(block_ms)
    entries.empty? ? idle : handle(entries)
    entries.size
  rescue Fenced
    @owned = false
    0
  end

  def release
    connection.exec_update("UPDATE checkpoints SET owner = NULL WHERE consumer = $1 AND partition = $2 AND owner = $3",
                           "release", [ kind, partition, @owner ])
    @owned = false
  end

  private

  def kind = self.class::KIND
  def lease = Pipeline.settings.lease_seconds
  def connection = ActiveRecord::Base.connection

  def read(block_ms)
    command = [ "XREAD", "COUNT", Pipeline.settings.batch ]
    command += [ "BLOCK", block_ms ] if block_ms
    reply = Pipeline.redis.call(*command, "STREAMS", Pipeline.stream(partition), position) or return []

    entries = reply.is_a?(Hash) ? reply.values.first : reply.first.last
    entries.map { |id, fields| [ id, JSON.parse(fields.each_slice(2).to_h.fetch("c")) ] }
  end

  # Call inside the transaction that does the work.
  def advance!(to, watermark_ms: nil)
    moved = connection.exec_update(<<~SQL, "advance", [ to, watermark_ms, lease, kind, partition, @owner, position ])
      UPDATE checkpoints SET position = $1, watermark_ms = COALESCE($2, watermark_ms),
             lease_until = now() + make_interval(secs => $3), updated_at = now()
      WHERE consumer = $4 AND partition = $5 AND owner = $6 AND position = $7
    SQL
    raise Fenced, "#{kind} #{partition}: somebody else owns it now" if moved.zero?
  end

  # Nothing new: renew the lease now and then.
  def idle
    now = Pipeline.now_ms
    return if @idle_at && now - @idle_at < 500

    renew(now)
    @idle_at = now
  end

  def renew(_now) = advance!(position)
end
