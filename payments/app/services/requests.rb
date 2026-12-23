# What merchants can ask for. Each method checks and reserves under a lock, and
# returns a new operation; it runs inside the transaction of Idempotency.run.
module Requests
  module_function

  def payment(merchant, amount:, currency:, source:, description:, capture:)
    payment = Payment.create!(uid: Pay.uid("pay"), merchant:, amount:, currency:, source:, description:)
    Operation.start!(kind: capture ? "charge" : "authorize", merchant:, payment:, amount:, currency:)
  end

  # Less than was authorized is fine; the provider lets go of the rest.
  def capture(payment, amount:)
    payment.lock!
    only_authorized(payment)
    amount ||= payment.amount
    invalid!("at most #{payment.amount} can be captured") if amount > payment.amount
    Operation.start!(kind: "capture", merchant: payment.merchant, payment:, amount:, currency: payment.currency)
  end

  def void(payment)
    payment.lock!
    only_authorized(payment)
    Operation.start!(kind: "void", merchant: payment.merchant, payment:, amount: payment.amount, currency: payment.currency)
  end

  # The money leaves the merchant's balance now, not when the provider answers.
  # Otherwise a payout in between could take it, and we would pay the refund.
  # The balance may go below zero: the customer gets their money either way, and
  # the merchant's next payments make up for it.
  def refund(payment, amount:)
    payment.lock!
    conflict!("only a captured payment can be refunded, this one is #{payment.status}") unless payment.status == "captured"
    left = payment.refundable
    conflict!("everything is refunded already") if left.zero?
    amount ||= left
    invalid!("at most #{left} can be refunded") if amount > left
    operation = Operation.start!(kind: "refund", merchant: payment.merchant, payment:, amount:, currency: payment.currency)
    Ledger.post("refund_requested", operation.uid, { payment.merchant_account => amount, Account.platform("refunds_in_transit", payment.currency) => -amount })
    operation
  end

  def payout(merchant, amount:, currency:)
    account = Account.for(merchant.id, "available", currency)
    account.lock! # two payouts at once: the second one sees what the first has left
    available = -account.balance
    conflict!("the available balance is #{available}", "insufficient_balance") if amount > available
    operation = Operation.start!(kind: "payout", merchant:, amount:, currency:)
    Ledger.post("payout_requested", operation.uid, { account => amount, Account.platform("payouts_in_transit", currency) => -amount })
    operation
  end

  def only_authorized(payment)
    conflict!("the payment is #{payment.status}, not authorized") unless payment.status == "authorized"
    busy = payment.operations.find_by(status: "pending")
    conflict!("a #{busy.kind} is on its way") if busy
  end

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_entity))
  def conflict!(message, code = "conflict") = raise(AppError.new(code, message, :conflict))
end
