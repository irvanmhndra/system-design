# A track a device may keep and play without a connection.
class OfflineLicense < ApplicationRecord
  # The app must come online within this long, or its downloads stop playing.
  VALID_FOR = 30.days
  MAX_DEVICES = 5
  MAX_TRACKS = 10_000

  self.primary_key = %i[user_id device_id track_id]

  belongs_to :user
  belongs_to :track

  scope :active, -> { where(expires_at: Time.current..) }
end
