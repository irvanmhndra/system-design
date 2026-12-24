class Track < ApplicationRecord
  belongs_to :artist

  def as_json(*)
    { id:, title:, artist: artist.name, genre:, duration_ms:, released_on: released_on.iso8601 }
  end
end
