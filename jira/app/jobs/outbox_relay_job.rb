# Moves committed events from the outbox (issue_events where published_at is
# null) to Sidekiq.
#
# Delivery is AT-LEAST-ONCE: if the process dies after pushing to Redis but
# before the UPDATE commits, the rows stay unpublished and the next run pushes
# them again. That's why FanOutNotificationsJob must be idempotent, and it is.
#
# Several relays can run at once (one per commit, plus the cron). FOR UPDATE
# SKIP LOCKED lets each one take rows nobody else is holding, so they never
# wait for each other or push the same row in parallel.
class OutboxRelayJob
  include Sidekiq::Job
  sidekiq_options queue: "default", retry: false # the next run picks up whatever this one missed

  BATCH = 100

  def perform
    loop do
      pushed = IssueEvent.transaction do
        ids = IssueEvent.where(published_at: nil).order(:id).limit(BATCH).lock("FOR UPDATE SKIP LOCKED").pluck(:id)
        next 0 if ids.empty?

        Sidekiq::Client.push_bulk("class" => FanOutNotificationsJob, "args" => ids.map { |id| [ id ] })
        IssueEvent.where(id: ids).update_all(published_at: Time.current)
        ids.size
      end
      break if pushed < BATCH
    end
  end
end
