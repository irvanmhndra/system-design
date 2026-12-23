# Double-entry bookkeeping: money is never "changed", it moves from one account to
# others, and what leaves equals what arrives. A bug that loses a cent can't be
# stored (Postgres checks the sum), and what was booked stays as it is.
#
# Debit is positive, credit negative. What we owe a merchant is a credit, so a
# merchant with $10 has a balance of -1000 here.
#
# Only merchants' accounts keep a running balance: a payout has to know it, and
# has to lock it. Our own accounts are part of every payment; one row with a
# running balance would make all payments in the world wait for each other. Their
# balance is the sum of the postings, when somebody asks.
module Ledger
  module_function

  # lines: { account => amount }. False when this was booked before.
  def post(kind, reference, lines)
    Entry.transaction do
      id = Entry.insert_all([ { kind:, reference: } ], unique_by: %i[kind reference], returning: :id).rows.dig(0, 0) or next false
      lines = lines.reject { |_, amount| amount.zero? }
      Posting.insert_all!(lines.map { |account, amount| { entry_id: id, account_id: account.id, amount: } }) if lines.any?
      # Always in the same order, so that two entries can't wait for each other.
      lines.select { |account, _| account.merchant_id }.sort_by { |account, _| account.id }.each do |account, amount|
        Account.where(id: account.id).update_all([ "balance = balance + ?", amount ])
      end
      true
    end
  end

  # What a merchant has, as people say it: positive.
  def balances(merchant)
    accounts = Account.where(merchant_id: merchant.id).to_a.group_by(&:currency)
    accounts.sort.map do |currency, list|
      amount = ->(kind) { -(list.find { |a| a.kind == kind }&.balance || 0) }
      { currency:, pending: amount["pending"], available: amount["available"] }
    end
  end
end
