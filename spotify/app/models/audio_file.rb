class AudioFile < ApplicationRecord
  self.primary_key = %i[track_id kbps]

  belongs_to :track
end
