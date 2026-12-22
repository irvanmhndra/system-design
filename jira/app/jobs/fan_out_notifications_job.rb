# One event -> one notification per interested person.
#
# It runs after the request, so a popular issue doesn't slow down whoever
# commented on it. It's safe to run twice (the outbox is at-least-once, and
# Sidekiq retries): the unique index on (user, event) makes a second run a no-op.
class FanOutNotificationsJob
  include Sidekiq::Job
  sidekiq_options queue: "default", retry: 5

  # An id, not the record: Sidekiq stores arguments as JSON, and by the time the
  # job runs the record may have changed or be gone.
  def perform(event_id)
    event = IssueEvent.find_by(id: event_id) or return

    recipients = event.issue.watchers.pluck(:user_id) | Array(event.data["mentioned_user_ids"])
    recipients -= [ event.actor_id ] # you don't need to be told what you just did
    return if recipients.empty?

    now = Time.current
    rows = recipients.map { |user_id| { user_id:, issue_event_id: event.id, created_at: now } }
    Notification.insert_all(rows, unique_by: [ :user_id, :issue_event_id ])
  end
end
