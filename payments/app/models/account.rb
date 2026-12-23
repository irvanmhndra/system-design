# provider_receivable  what the provider has collected and not yet paid us
# bank                 our bank account
# pending, available   what we owe a merchant: not yet, and now
# refunds_in_transit   taken from a merchant for a refund that isn't certain yet
# payouts_in_transit   the same for a payout
# fee_revenue          what we earn
# provider_costs       what the provider keeps
# suspense             money that a report has and we can't explain (or the other way round)
class Account < ApplicationRecord
  belongs_to :merchant, optional: true
  has_many :postings

  PLATFORM = %w[provider_receivable bank refunds_in_transit payouts_in_transit fee_revenue provider_costs suspense].freeze
  MERCHANT = %w[pending available].freeze

  def self.for(merchant_id, kind, currency)
    raise ArgumentError, kind unless (merchant_id ? MERCHANT : PLATFORM).include?(kind)

    find_by(merchant_id:, kind:, currency:) || begin
      insert_all([ { merchant_id:, kind:, currency:, balance: merchant_id && 0 } ])
      find_by!(merchant_id:, kind:, currency:)
    end
  end

  def self.platform(kind, currency) = self.for(nil, kind, currency)
end
