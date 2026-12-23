class Merchant < ApplicationRecord
  has_many :payments
  has_many :operations
  has_many :events

  def self.digest(api_key) = Digest::SHA256.hexdigest(api_key)

  # Our price for a captured amount: rounded half up, never more than the amount.
  def fee_for(amount) = [ (amount * fee_bps + 5_000) / 10_000 + fee_fixed, amount ].min

  # Derived, so there is no table of secrets to steal.
  def webhook_secret = "whsec_#{OpenSSL::HMAC.hexdigest('SHA256', Rails.application.key_generator.generate_key('merchant webhooks'), uid)}"

  def as_public = { id: uid, name:, webhook_url:, fee_bps:, fee_fixed: }
end
