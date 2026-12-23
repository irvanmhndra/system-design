# Does everything add up? The same facts are in more than one place (statuses,
# running balances, postings), and they must tell the same story.
module Audit
  CHECKS = {
    "an entry doesn't balance" => <<~SQL,
      SELECT entry_id::text, SUM(p.amount) FROM postings p JOIN accounts a ON a.id = account_id GROUP BY entry_id, a.currency HAVING SUM(p.amount) <> 0
    SQL
    "a running balance isn't the sum of its postings" => <<~SQL,
      SELECT a.id::text, a.balance - COALESCE(SUM(p.amount), 0) FROM accounts a LEFT JOIN postings p ON p.account_id = a.id
      WHERE a.merchant_id IS NOT NULL GROUP BY a.id HAVING a.balance <> COALESCE(SUM(p.amount), 0)
    SQL
    "the provider owes us something else than the operations that weren't settled" => <<~SQL,
      WITH expected AS (SELECT currency, SUM(CASE kind WHEN 'refund' THEN -amount ELSE amount END) AS amount FROM operations
                        WHERE status = 'succeeded' AND settled_at IS NULL AND kind IN ('charge', 'capture', 'refund') GROUP BY currency)
      %{compare}
    SQL
    "refunds in transit aren't the pending refunds" => <<~SQL,
      WITH expected AS (SELECT currency, -SUM(amount) AS amount FROM operations WHERE status = 'pending' AND kind = 'refund' GROUP BY currency)
      %{compare}
    SQL
    "payouts in transit aren't the pending payouts" => <<~SQL,
      WITH expected AS (SELECT currency, -SUM(amount) AS amount FROM operations WHERE status = 'pending' AND kind = 'payout' GROUP BY currency)
      %{compare}
    SQL
    "a merchant's pending balance isn't what their payments say" => <<~SQL,
      WITH refunds AS (SELECT payment_id, SUM(amount) AS amount FROM operations WHERE kind = 'refund' AND status <> 'failed' GROUP BY payment_id),
           expected AS (SELECT merchant_id, currency, SUM(captured_amount - fee - COALESCE(r.amount, 0)) AS amount
                        FROM payments p LEFT JOIN refunds r ON r.payment_id = p.id WHERE status = 'captured' AND released_at IS NULL GROUP BY 1, 2)
      SELECT a.id::text, a.balance + COALESCE(e.amount, 0) FROM accounts a LEFT JOIN expected e USING (merchant_id, currency)
      WHERE a.kind = 'pending' AND a.balance <> -COALESCE(e.amount, 0)
    SQL
    "a payment's refunded amount isn't the sum of its refunds" => <<~SQL
      SELECT p.uid, p.refunded_amount - COALESCE(SUM(o.amount), 0) FROM payments p LEFT JOIN operations o ON o.payment_id = p.id AND o.kind = 'refund' AND o.status = 'succeeded'
      GROUP BY p.id HAVING p.refunded_amount <> COALESCE(SUM(o.amount), 0)
    SQL
  }.freeze
  ACCOUNT = { 2 => "provider_receivable", 3 => "refunds_in_transit", 4 => "payouts_in_transit" }.freeze
  COMPARE = <<~SQL.freeze
    , booked AS (SELECT a.currency, SUM(p.amount) AS amount FROM postings p JOIN accounts a ON a.id = p.account_id WHERE a.kind = '%{kind}' GROUP BY a.currency)
    SELECT currency, COALESCE(b.amount, 0) - COALESCE(e.amount, 0) FROM booked b FULL JOIN expected e USING (currency) WHERE COALESCE(b.amount, 0) <> COALESCE(e.amount, 0)
  SQL

  module_function

  # One snapshot for all: payments go on meanwhile.
  def run
    Account.transaction(isolation: :repeatable_read) do
      problems = CHECKS.each_with_index.flat_map do |(name, sql), i|
        sql = sql.sub("%{compare}", COMPARE.sub("%{kind}", ACCOUNT[i].to_s))
        Account.connection.select_rows(sql).map { |what, difference| "#{name}: #{what}, off by #{difference.to_i}" }
      end
      { ok: problems.empty?, problems:, accounts: }
    end
  end

  # The trial balance: every column adds up to zero.
  def accounts
    rows = Account.connection.select_rows("SELECT a.kind, a.currency, SUM(p.amount) FROM postings p JOIN accounts a ON a.id = p.account_id GROUP BY 1, 2 ORDER BY 2, 1")
    rows.map { |kind, currency, balance| { kind:, currency:, balance: balance.to_i } }
  end
end
