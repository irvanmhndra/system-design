# issue_events doubles as the outbox. Sidekiq keeps jobs in Redis, outside the
# Postgres transaction, so instead of pushing a job inside the transaction (it
# would run even if the transaction rolled back) or after it (it's lost if the
# process dies in between), we commit the event row with the change and let
# OutboxRelayJob push it to Sidekiq afterwards.
class AddOutboxToIssueEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :issue_events, :published_at, :datetime

    # Only the unsent rows, so the relay's query stays fast however much history piles up.
    add_index :issue_events, :id, where: "published_at IS NULL", name: "index_issue_events_unpublished"
  end
end
