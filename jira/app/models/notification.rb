class Notification < ApplicationRecord
  belongs_to :user
  belongs_to :issue_event

  scope :with_details, -> { includes(issue_event: [ :actor, { issue: :project } ]) }

  def as_json(*)
    event = issue_event
    { id:, event_id: issue_event_id, read: read_at.present?, issue_key: event.issue.key, kind: event.kind, actor: event.actor.summary, data: event.data, created_at: }
  end
end
