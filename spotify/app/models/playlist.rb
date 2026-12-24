class Playlist < ApplicationRecord
  MAX_ITEMS = 10_000

  belongs_to :user
  has_many :items, -> { order(:rank, :id) }, class_name: "PlaylistItem"
  has_many :collaborators, class_name: "PlaylistCollaborator"

  def owner?(someone) = user_id == someone.id
  def collaborator?(someone) = collaborators.exists?(user_id: someone.id)

  def as_json(*)
    { id:, name:, owner: user.name, collaborative:, public:, version:, items_count:, updated_at: updated_at.iso8601(3) }
  end
end
