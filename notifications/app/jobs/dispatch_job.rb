# Moves what's due from Postgres to the Sidekiq queues. One loop does the work
# of four features:
# - new notifications (the outbox: saved first, queued after)
# - send_at and quiet hours (due_at is in the future until it isn't)
# - retries (a failed delivery is pending again, due a bit later)
# - lost work (a worker died: its lease ran out)
class DispatchJob
  include Sidekiq::Job
  sidekiq_options queue: "critical", retry: false # the next tick is the retry

  # Backpressure: with a million deliveries due, the rest waits in Postgres. If
  # all of them went to Redis, the last ones would still be queued when their
  # lease ran out, get pushed again, and the queue would only grow.
  MAX_QUEUED = 5000

  CLAIM = <<~SQL.squish
    UPDATE deliveries SET status = 'queued', leased_until = :lease, updated_at = :now
    WHERE id IN (
      SELECT id FROM deliveries WHERE status = 'pending' AND priority = :priority AND due_at <= :now
      ORDER BY due_at LIMIT :room FOR UPDATE SKIP LOCKED
    ) RETURNING id
  SQL

  def perform
    release_expired_leases
    %w[critical default bulk].each { |priority| dispatch(priority) }
  end

  private

  # Commit first, then push. If we die in between, or Redis does, the lease runs
  # out and the delivery comes round again.
  def dispatch(priority)
    room = MAX_QUEUED - Sidekiq::Queue.new(priority).size
    return unless room.positive?

    sql = Delivery.sanitize_sql_array([ CLAIM, { priority:, now: Time.current, lease: Delivery::QUEUE_LEASE.from_now, room: } ])
    ids = Delivery.returning_values(sql)
    Sidekiq::Client.push_bulk("class" => DeliverJob, "queue" => priority, "args" => ids.map { |id| [ id ] }) if ids.any?
  end

  # Lost in the queue: nobody's fault, again. Lost while sending: a worker died
  # with it, and that counts as a failure. Otherwise a message that kills every
  # worker that touches it would go round for ever.
  def release_expired_leases
    lost = Delivery.where(leased_until: ..Time.current)
    lost.where(status: "queued").update_all([ "status = 'pending', due_at = :now, updated_at = :now", { now: Time.current } ])
    lost.where(status: "sending").update_all([ <<~SQL.squish, { now: Time.current, max: Delivery::MAX_FAILURES } ])
      status = CASE WHEN failures + 1 >= :max THEN 'dead' ELSE 'pending' END,
      failures = failures + 1, reason = 'the worker died', leased_until = NULL, due_at = :now, updated_at = :now
    SQL
  end
end
