# Append-only: history is never edited, only added to. The one exception is
# published_at, which OutboxRelayJob sets with update_all (the row also serves
# as the outbox, see Events).
class IssueEvent < ApplicationRecord
  belongs_to :issue
  belongs_to :actor, class_name: "User"

  def readonly? = persisted?

  def as_json(*)
    { id:, kind:, actor: actor.summary, data:, created_at: }
  end
end
