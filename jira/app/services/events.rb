# Every change to an issue goes through here, inside the change's transaction.
#
# The event row is the outbox: it commits or rolls back with the change. Right
# after the outermost transaction commits we ask OutboxRelayJob to push it to
# Sidekiq; the relay's cron run catches any event that request couldn't push.
#
# Why not push FanOutNotificationsJob to Sidekiq here? Redis isn't part of the
# Postgres transaction:
# - push inside the transaction: the job runs even if the transaction rolls
#   back, or runs before COMMIT and can't find the row;
# - push after COMMIT: if the process dies in between, the job is lost.
module Events
  def self.record(issue, actor, kind, data = {})
    IssueEvent.create!(issue:, actor:, kind:, data:).tap do
      ActiveRecord.after_all_transactions_commit { relay_now }
    end
  end

  # The change is committed, so whatever happens here must not turn the answer
  # into an error: the client would send it again.
  def self.relay_now
    OutboxRelayJob.perform_async
  rescue RedisClient::Error => e
    Rails.logger.warn("Redis is down, the event waits for the cron: #{e.message}")
  end
  private_class_method :relay_now
end
