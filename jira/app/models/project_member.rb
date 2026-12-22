class ProjectMember < ApplicationRecord
  ROLES = %w[admin member viewer].freeze

  belongs_to :project
  belongs_to :user

  validates :role, inclusion: { in: ROLES }

  def as_json(*)
    user.summary.merge(role:)
  end
end
