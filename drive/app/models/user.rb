class User < ApplicationRecord
  has_many :nodes, foreign_key: :owner_id, inverse_of: :owner

  validates :handle, format: { with: /\A[a-z0-9_]+\z/ }, uniqueness: true
  validates :name, presence: true

  after_create { nodes.create!(kind: "folder", name: "My Drive") }

  def root = nodes.find_by!(parent_id: nil)
  def summary = { id:, handle:, name: }
end
