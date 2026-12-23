# One thing we asked the provider for. "pending" means: we don't know. The money
# may have moved or not, and only the provider can say.
class Operation < ApplicationRecord
  belongs_to :merchant
  belongs_to :payment, optional: true

  PREFIX = { "refund" => "re", "payout" => "po" }.freeze

  def pending? = status == "pending"
  def succeeded? = status == "succeeded"

  # Written before the provider is asked, in the same transaction as what it is
  # for. If this process dies in the next moment, the row is what a worker finds.
  # The lease is ours from the start: the caller is about to do it.
  def self.start!(kind:, merchant:, amount:, currency:, payment: nil)
    create!(uid: Pay.uid(PREFIX.fetch(kind, "op")), kind:, merchant:, payment:, amount:, currency:,
            attempts: 1, next_attempt_at: Time.current + Pay.settings.lease_seconds)
  end

  # What the provider's report adds to what it owes us.
  def signed_amount = kind == "refund" ? -amount : amount

  def as_public
    { id: uid, kind:, status:, amount:, currency:, payment_id: payment&.uid, failure_code:, created_at: created_at.iso8601(3) }
  end
end
