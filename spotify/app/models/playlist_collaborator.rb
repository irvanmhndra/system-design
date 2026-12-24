class PlaylistCollaborator < ApplicationRecord
  self.primary_key = %i[playlist_id user_id]

  belongs_to :playlist
  belongs_to :user
end
