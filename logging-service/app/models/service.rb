class Service < ApplicationRecord
  validates :name, presence: true, uniqueness: true, format: { with: /\A[a-z0-9][a-z0-9_-]{0,62}\z/ }

  # Returns [service, plain_api_key]. Only the digest is stored.
  def self.register!(name, rate_limit_per_minute: 60_000)
    key = "lk_#{SecureRandom.urlsafe_base64(24)}"
    [ create!(name:, rate_limit_per_minute:, api_key_digest: digest(key)), key ]
  end

  def self.authenticate(key) = key.present? ? find_by(api_key_digest: digest(key)) : nil
  def self.digest(key) = OpenSSL::Digest::SHA256.hexdigest(key)
end
