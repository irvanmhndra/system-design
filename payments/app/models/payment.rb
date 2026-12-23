# processing ─► authorized ─► captured (then refunds)
#     │             └───────► canceled
#     ├───────────────────► captured (charge: both at once)
#     └───────────────────► failed
#
# The status only says what is certain. What is on its way is an operation.
class Payment < ApplicationRecord
  belongs_to :merchant
  has_many :operations

  # What refunds may still take. A refund on its way counts: it may well succeed.
  def refundable = captured_amount - refund_total
  def refund_total = operations.where(kind: "refund").where.not(status: "failed").sum(:amount).to_i

  # Where this payment's money is on the merchant's side.
  def merchant_account = Account.for(merchant_id, released_at ? "available" : "pending", currency)

  def as_public
    pending = operations.select(&:pending?)
    {
      id: uid, status:, amount:, currency:, captured_amount:, refunded_amount:, fee:, source:, description:, failure_code:,
      refund_pending_amount: pending.select { |op| op.kind == "refund" }.sum(&:amount),
      pending_operation: pending.find { |op| op.kind != "refund" }&.kind,
      version:, created_at: created_at.iso8601(3)
    }
  end
end
