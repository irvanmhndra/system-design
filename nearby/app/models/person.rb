class Person < ApplicationRecord
  def self.digest(token) = Digest::SHA256.hexdigest(token)

  # Returns the person and the token, which is shown once and not stored.
  def self.register(role, name)
    token = "tk_#{SecureRandom.hex(20)}"
    [ create!(role:, name:, token_digest: digest(token)), token ]
  end
end
