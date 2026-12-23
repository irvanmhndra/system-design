# Carries operations out. The provider is never called inside a transaction: that
# would hold locks for as long as it likes to take.
#
#   1. commit "I'm going to do this"   Operation.start!
#   2. ask the provider                here
#   3. commit what it said             Settle
#
# A crash between any two of them leaves a pending operation, whose lease runs
# out, and a worker asks again with the same key.
module Operations
  module_function

  # For whoever holds the lease.
  def perform(operation)
    result = ProviderClient.perform(operation)
    result.outcome == :unknown ? postpone(operation, result.code) : Settle.call(operation.id, result)
    operation.reload
  end

  # The client asked again: help along, unless somebody is at it right now.
  def resume(operation)
    due = Operation.where(id: operation.id, status: "pending").where(next_attempt_at: ..Time.current)
    due.update_all(lease).positive? ? perform(operation.reload) : operation
  end

  # The next operation whose lease or waiting time is over.
  def work_one
    operation = Operation.transaction do
      due = Operation.where(status: "pending").where(next_attempt_at: ..Time.current)
      due.order(:next_attempt_at).lock("FOR UPDATE SKIP LOCKED").first&.tap { |row| Operation.where(id: row.id).update_all(lease) }
    end
    operation && perform(operation.reload)
  end

  def lease = [ "attempts = attempts + 1, next_attempt_at = ?", Time.current + Pay.settings.lease_seconds ]

  # Still unknown. After many attempts a person has to look (or a settlement
  # report tells). It never becomes "failed" by itself: that would be a guess
  # about somebody's money.
  def postpone(operation, why)
    given_up = operation.attempts >= Pay.settings.max_attempts
    next_attempt_at = given_up ? nil : Time.current + Pay.backoff(Pay.settings.retry_seconds, operation.attempts)
    changed = Operation.where(id: operation.id, status: "pending").update_all(last_error: why, next_attempt_at:)
    Discrepancy.record("no_answer", operation.uid, "#{operation.kind} of #{operation.amount} #{operation.currency}: #{why} after #{operation.attempts} attempts") if given_up && changed.positive?
  end
end
