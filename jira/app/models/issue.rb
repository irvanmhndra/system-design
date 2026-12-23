class Issue < ApplicationRecord
  TYPES = %w[epic story task bug].freeze
  KEY_FORMAT = /\A([A-Z][A-Z0-9]{1,9})-([1-9]\d{0,9})\z/

  belongs_to :project
  belongs_to :status
  belongs_to :assignee, class_name: "User", optional: true
  belongs_to :reporter, class_name: "User"
  belongs_to :sprint, optional: true
  belongs_to :parent, class_name: "Issue", optional: true
  has_many :events, class_name: "IssueEvent", dependent: :destroy
  has_many :comments, dependent: :destroy
  has_many :watchers, dependent: :destroy

  enum :priority, { lowest: 1, low: 2, medium: 3, high: 4, highest: 5 }, validate: true

  validates :title, presence: true, length: { maximum: 255 }
  validates :issue_type, inclusion: { in: TYPES, message: "must be one of #{TYPES.join(", ")}" }
  validates :parent, absence: { message: "must be empty for an epic" }, if: -> { issue_type == "epic" }
  validates :story_points, numericality: { only_integer: true, in: 0..1000 }, allow_nil: true
  validate :children_need_an_epic, on: :update, if: :issue_type_changed?

  # Everything as_json touches, so a list of issues costs a fixed number of queries.
  scope :with_details, -> { includes(:project, :status, :assignee, :reporter, :parent) }

  def key = "#{project.key}-#{number}"

  def children_need_an_epic
    return if issue_type == "epic" || !Issue.exists?(parent_id: id)

    errors.add(:issue_type, "must stay epic while other issues belong to it")
  end
  private :children_need_an_epic

  def as_json(*)
    {
      id:, key:, issue_type:, title:, description:, priority:,
      status: status.summary,
      assignee: assignee&.summary,
      reporter: reporter.summary,
      sprint_id:,
      parent_key: parent && "#{project.key}-#{parent.number}",
      story_points:, rank:, resolved_at:,
      version: lock_version,
      created_at:, updated_at:
    }
  end
end
