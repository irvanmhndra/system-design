# The provider has answered: books the outcome of an operation, once. The answer
# can come from three sides (the call itself, a webhook, a settlement report), in
# any order and more than once; whoever is first does this, the others find it done.
class Settle
  # Returns whether anything changed.
  def self.call(operation_id, result) = new(operation_id, result).call

  def initialize(operation_id, result)
    @id = operation_id
    @result = result
  end

  def call
    Operation.transaction do
      # Always the payment first, then the operation, then accounts.
      payment_id = Operation.where(id: @id).pick(:payment_id)
      @payment = Payment.lock.find(payment_id) if payment_id
      @operation = Operation.lock.find(@id)
      next contradiction unless @operation.pending?

      succeeded = @result.outcome == :succeeded
      @operation.update!(status: succeeded ? "succeeded" : "failed", provider_ref: @result.ref, failure_code: @result.code,
                         finished_at: Time.current, next_attempt_at: nil, last_error: nil)
      send(:"#{@operation.kind}_#{succeeded ? 'succeeded' : 'failed'}")
      Discrepancy.open.where(kind: "no_answer", reference: @operation.uid).update_all(resolved_at: Time.current, note: "the provider answered: #{@operation.status}")
      true
    end
  end

  private

  attr_reader :operation, :payment

  def amount = operation.amount
  def platform(kind) = Account.platform(kind, operation.currency)

  # Yes and no for the same operation: we have booked one of them already.
  def contradiction
    if operation.succeeded? != (@result.outcome == :succeeded)
      Discrepancy.record("contradiction", operation.uid, "#{operation.kind}: we have #{operation.status}, the provider now says #{@result.outcome}")
    end
    false
  end

  def change(event, **attributes)
    payment.update!(version: payment.version + 1, **attributes)
    Event.emit(payment.merchant, event, payment)
  end

  def charge_succeeded = captured
  def capture_succeeded = captured
  def charge_failed = change("payment.failed", status: "failed", provider_ref: operation.provider_ref, failure_code: operation.failure_code)
  def authorize_failed = charge_failed
  def authorize_succeeded = change("payment.authorized", status: "authorized", provider_ref: operation.provider_ref)
  def capture_failed = change("payment.capture_failed", failure_code: operation.failure_code)
  def void_succeeded = change("payment.canceled", status: "canceled")
  def void_failed = change("payment.cancel_failed", failure_code: operation.failure_code)

  def captured
    fee = payment.merchant.fee_for(amount)
    Ledger.post("capture", operation.uid, {
      platform("provider_receivable") => amount,
      Account.for(payment.merchant_id, "pending", payment.currency) => -(amount - fee),
      platform("fee_revenue") => -fee
    })
    change("payment.captured", status: "captured", captured_amount: amount, fee:, failure_code: nil,
           provider_ref: payment.provider_ref || operation.provider_ref, available_at: Time.current + Pay.settings.hold_seconds)
  end

  def refund_succeeded
    Ledger.post("refund", operation.uid, { platform("refunds_in_transit") => amount, platform("provider_receivable") => -amount })
    change("payment.refunded", refunded_amount: payment.refunded_amount + amount)
  end

  # The merchant gets it back where the payment's money is now.
  def refund_failed
    Ledger.post("refund_failed", operation.uid, { platform("refunds_in_transit") => amount, payment.merchant_account => -amount })
    change("payment.refund_failed")
  end

  def payout_succeeded
    Ledger.post("payout", operation.uid, { platform("payouts_in_transit") => amount, platform("bank") => -amount })
    Event.emit(operation.merchant, "payout.paid", operation)
  end

  def payout_failed
    Ledger.post("payout_failed", operation.uid, { platform("payouts_in_transit") => amount, Account.for(operation.merchant_id, "available", operation.currency) => -amount })
    Event.emit(operation.merchant, "payout.failed", operation)
  end
end
