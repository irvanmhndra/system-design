class User < ApplicationRecord
  has_many :uploads, dependent: :restrict_with_exception
  has_many :videos, dependent: :restrict_with_exception

  validates :name, presence: true, length: { maximum: 50 }

  def self.digest(token) = Digest::SHA256.hexdigest(token)
  def self.authenticate(token) = token.present? ? find_by(token_digest: digest(token)) : nil

  # Returns the user and its token. Only a digest is stored; the token is shown once.
  def self.create_with_token!(name:)
    token = "yt_#{SecureRandom.hex(20)}"
    [ create!(name:, token_digest: digest(token)), token ]
  end
end
