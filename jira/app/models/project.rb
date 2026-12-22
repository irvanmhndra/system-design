class Project < ApplicationRecord
  DEFAULT_WORKFLOW = {
    "To Do" => "todo", "In Progress" => "in_progress", "In Review" => "in_progress", "Done" => "done"
  }.freeze
  DEFAULT_MOVES = {
    "To Do" => [ "In Progress" ],
    "In Progress" => [ "To Do", "In Review" ],
    "In Review" => [ "In Progress", "Done" ],
    "Done" => [ "In Progress" ] # reopen
  }.freeze

  belongs_to :organization
  has_many :project_members, dependent: :destroy
  has_many :members, through: :project_members, source: :user
  has_many :statuses, -> { order(:position) }, dependent: :destroy, inverse_of: :project
  has_many :workflow_transitions, dependent: :destroy
  has_many :sprints, dependent: :destroy
  has_many :issues, dependent: :destroy

  validates :name, presence: true
  validates :key, format: { with: /\A[A-Z][A-Z0-9]{1,9}\z/, message: "must be 2-10 uppercase letters or digits" },
                  uniqueness: { scope: :organization_id }

  # One atomic UPDATE, so two concurrent creates can't get the same number.
  # The row lock is held until the caller's transaction commits. A rollback
  # undoes the bump too, so numbers have no gaps. Must run inside a transaction.
  def next_number!
    self.class.returning_values(self.class.sanitize_sql_array([ <<~SQL.squish, id ])).first
      UPDATE projects SET issue_counter = issue_counter + 1 WHERE id = ? RETURNING issue_counter
    SQL
  end

  def role_of(user) = project_members.find_by(user:)&.role

  def member?(user) = project_members.exists?(user:)

  def initial_status = statuses.first

  def as_json(*)
    { id:, key:, name:, created_at: }
  end

  def workflow_json
    moves = workflow_transitions.group_by(&:from_status_id)
    by_id = statuses.index_by(&:id)
    statuses.map do |status|
      status.summary.merge(transitions_to: moves.fetch(status.id, []).map { |move| by_id.fetch(move.to_status_id).name })
    end
  end
end
