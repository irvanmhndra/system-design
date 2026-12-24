require "digest"

# A listener. Every listener pays the same subscription (see Royalties).
class User < ApplicationRecord
  has_many :plays

  # Only the SHA-256 of a token is stored: a copy of the database can't be
  # used to listen as somebody else.
  def self.digest(token) = Digest::SHA256.hexdigest(token.to_s)

  def self.authenticate(token)
    return if token.blank?

    find_by(token_digest: digest(token))
  end

  # Returns [user, token]; the token is shown once and never stored.
  def self.create_with_token!(token: SecureRandom.urlsafe_base64(24), **attributes)
    [ create!(token_digest: digest(token), **attributes), token ]
  end
end
