class PlaylistItem < ApplicationRecord
  belongs_to :playlist
  belongs_to :track
  belongs_to :added_by, class_name: "User"

  def as_json(*)
    { id:, track: track.as_json, added_by: added_by.name, added_at: created_at.iso8601(3) }
  end
end
