# After a while (HOLD_SECONDS) a payment's money becomes available for payouts.
# Most customers who complain do it in the first days, and money that was paid
# out is hard to get back.
module Release
  def self.work_one
    Payment.transaction do
      payment = Payment.where(released_at: nil).where(available_at: ..Time.current).order(:available_at).lock("FOR UPDATE SKIP LOCKED").first or next
      amount = payment.captured_amount - payment.fee - payment.refund_total # below zero after a full refund: the fee stays
      Ledger.post("release", payment.uid, {
        Account.for(payment.merchant_id, "pending", payment.currency) => amount,
        Account.for(payment.merchant_id, "available", payment.currency) => -amount
      })
      payment.update!(released_at: Time.current)
      payment
    end
  end
end
