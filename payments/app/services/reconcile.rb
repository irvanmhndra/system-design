# The provider's settlement report says which payments and refunds are in the
# money it sent to our bank. Each line is compared with what we have. This is the
# last net: whatever went wrong before, in our code or theirs, shows up here.
#
# Every line is a transaction of its own and is booked once, so an import that
# died in the middle is simply started again. (All lines in one transaction would
# lock thousands of payments in the order of the report, against everybody else.)
class Reconcile
  # Imports the reports that aren't finished.
  def self.run
    done = SettlementReport.where.not(completed_at: nil).pluck(:uid).to_set
    ProviderClient.reports.reject { |uid| done.include?(uid) }.each { |uid| import(ProviderClient.report(uid)) }
  end

  def self.import(data) = new(data).import

  def initialize(data)
    @data = data
    @lines = data.fetch("lines")
  end

  def import
    SettlementReport.insert_all([ { uid: @data.fetch("id"), closed_at: @data.fetch("closed_at"), line_count: @lines.size } ], unique_by: :uid)
    @report = SettlementReport.find_by!(uid: @data["id"])
    @lines.each_with_index { |line, number| book(line, number) }
    check_total
    look_for_missing
    @report.update!(completed_at: Time.current)
  end

  private

  def book(line, number)
    SettlementLine.transaction do
      row = { report_id: @report.id, line_no: number, line:, outcome: "" }
      next if SettlementLine.insert_all([ row ], unique_by: %i[report_id line_no], returning: :line_no).rows.empty?

      operation = Operation.find_by(uid: line["key"])
      # We were still waiting for an answer to this one. Here it is.
      Settle.call(operation.id, ProviderClient::Result.new(outcome: :succeeded, ref: line["id"], code: nil)) if operation&.pending?
      operation&.lock!

      problem, expected = compare(line, operation)
      reference = "#{@report.uid}/#{number}"
      Discrepancy.record(problem, reference, describe(line, operation)) if problem
      post(line, expected, reference)
      operation.update!(settled_at: Time.current) if expected.nonzero?
      # A line that was missing before.
      Discrepancy.open.where(kind: "missing", reference: line["key"]).update_all(resolved_at: Time.current, note: "it is in report #{@report.uid}") if expected.nonzero?
      SettlementLine.where(report_id: @report.id, line_no: number).update_all(outcome: problem || "matched")
    end
  end

  # What is wrong, and how much of the line we were waiting for.
  def compare(line, operation)
    if operation.nil? || operation.currency != line["currency"] then [ "unknown_line", 0 ]
    elsif !operation.succeeded? then [ "failed_here", 0 ]
    elsif operation.settled_at then [ "settled_twice", 0 ]
    elsif operation.signed_amount != line["amount"] then [ "wrong_amount", operation.signed_amount ]
    else [ nil, operation.signed_amount ]
    end
  end

  # The bank gets what the report says, because that is what arrives. What we
  # can't explain goes to an account of its own, until a person has found out.
  def post(line, expected, reference)
    account = ->(kind) { Account.platform(kind, line["currency"]) }
    amount, fee = line.values_at("amount", "fee")
    Ledger.post("settlement", reference, {
      account["bank"] => amount - fee, account["provider_costs"] => fee,
      account["provider_receivable"] => -expected, account["suspense"] => expected - amount
    })
  end

  def describe(line, operation)
    ours = operation ? "#{operation.kind} #{operation.status} #{operation.signed_amount} #{operation.currency}" : "nothing"
    "the report has #{line['kind']} #{line['amount']} #{line['currency']} for #{line['key']}, we have #{ours}"
  end

  def check_total
    totals = @lines.group_by { |line| line["currency"] }.transform_values { |lines| lines.sum { |line| line["amount"] - line["fee"] } }
    Discrepancy.record("wrong_total", @report.uid, "the lines add up to #{totals.to_json}, the report says #{@data['totals'].to_json}") if totals != @data["totals"]
  end

  # We say it succeeded, the provider doesn't pay for it. With some patience for
  # what happened while the report was made: that is in the next one.
  def look_for_missing
    Operation.where(status: "succeeded", settled_at: nil, kind: %w[charge capture refund]).where(finished_at: ...(@report.closed_at - Pay.settings.settlement_grace)).find_each do |operation|
      Discrepancy.record("missing", operation.uid, "#{operation.kind} of #{operation.amount} #{operation.currency} isn't in report #{@report.uid} or any before")
    end
  end
end
