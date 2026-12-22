class Watcher < ApplicationRecord
  belongs_to :issue
  belongs_to :user

  # Safe to call repeatedly and concurrently: the unique index decides.
  def self.add(issue, users)
    rows = Array(users).compact.uniq.map { |user| { issue_id: issue.id, user_id: user.id, created_at: Time.current } }
    insert_all(rows, unique_by: [ :issue_id, :user_id ]) if rows.any?
  end
end
