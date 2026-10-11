class User < ApplicationRecord
  # Above this many followers we stop pushing tweets into every follower's
  # timeline (fan-out on write) and merge them in at read time instead.
  CELEBRITY_THRESHOLD = Integer(ENV.fetch("CELEBRITY_THRESHOLD", 10_000))

  has_many :tweets, dependent: :destroy
  has_many :following_edges, class_name: "Follow", foreign_key: :follower_id, inverse_of: :follower, dependent: :delete_all
  has_many :follower_edges, class_name: "Follow", foreign_key: :followee_id, inverse_of: :followee, dependent: :delete_all
  has_many :followees, through: :following_edges
  has_many :followers, through: :follower_edges

  normalizes :handle, with: ->(h) { h.strip.downcase }
  validates :handle, presence: true, uniqueness: true, format: { with: /\A[a-z0-9_]{1,15}\z/ }
  validates :name, presence: true, length: { maximum: 50 }

  # Returns [user, plain_token]. Only the SHA-256 digest is stored, so a leaked
  # database doesn't leak working tokens.
  def self.register!(handle:, name:)
    token = SecureRandom.urlsafe_base64(32)
    [ create!(handle:, name:, api_token_digest: digest(token)), token ]
  end

  def self.authenticate(token) = token.present? ? find_by(api_token_digest: digest(token)) : nil

  def self.digest(token) = OpenSSL::Digest::SHA256.hexdigest(token)

  def celebrity? = followers_count >= CELEBRITY_THRESHOLD

  def as_json(*) = { handle:, name:, followers_count:, following_count:, tweets_count: }
end
