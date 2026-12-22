class Sprint < ApplicationRecord
  belongs_to :project
  has_many :issues, dependent: :nullify

  validates :name, presence: true

  def as_json(*)
    { id:, name:, goal:, state:, started_at:, completed_at:, committed_points:, completed_points: }
  end
end
