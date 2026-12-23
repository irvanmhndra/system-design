class Advertiser < ApplicationRecord
  has_many :ads, dependent: :restrict_with_exception

  # Only a digest of the key is stored, so a copy of the database holds no usable keys.
  def self.digest(key) = Digest::SHA256.hexdigest(key)

  def self.authenticate(key)
    key.present? ? find_by(api_key_digest: digest(key)) : nil
  end

  # Returns the advertiser and its key. The key is shown once and never again.
  def self.create_with_key!(name:)
    key = "ak_#{SecureRandom.hex(20)}"
    [ create!(name:, api_key_digest: digest(key)), key ]
  end
end
