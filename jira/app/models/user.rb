class User < ApplicationRecord
  belongs_to :organization
  has_many :project_members, dependent: :destroy
  has_many :projects, through: :project_members

  validates :handle, format: { with: /\A[a-z0-9_]+\z/ }, uniqueness: { scope: :organization_id }
  validates :name, presence: true

  def summary = { id:, handle:, name: }
end
