require "rails_helper"

RSpec.describe Reconcile do
  let(:shop) { merchant }

  def fault(report, kind) = report[:faults].fetch(kind)

  it "matches what the provider paid, and books its fee" do
    payment = pay(shop, 1000)
    refund(payment, 200)
    pay(shop, 500, capture: false) # moved no money, so it isn't in there
    provider.close_report
    2.times { described_class.run }
    expect(SettlementLine.pluck(:outcome)).to eq(%w[matched matched])
    expect(discrepancies).to eq([])
    expect(ledger).to eq("bank" => 790, "provider_costs" => 10, "pending" => -770, "fee_revenue" => -30)
  end

  it "finds every kind of mistake, and still books what arrived" do
    payments = Array.new(6) { |i| pay(shop, 1000 + i) }
    report = provider.close_report(faults: %w[missing wrong_amount unknown twice wrong_total])
    described_class.run
    uid = report[:id]
    lines = report[:lines].map { |l| l[:key] }
    expect(discrepancies).to contain_exactly(
      [ "missing", fault(report, "missing") ], [ "wrong_amount", "#{uid}/#{lines.index(fault(report, 'wrong_amount'))}" ],
      [ "unknown_line", "#{uid}/#{lines.index(fault(report, 'unknown'))}" ], [ "settled_twice", "#{uid}/#{lines.rindex(fault(report, 'twice'))}" ], [ "wrong_total", uid ]
    )
    expect(ledger["bank"]).to eq(report[:lines].sum { |l| l[:amount] - l[:fee] })
    expect(ledger["suspense"]).to eq(-(100 + 777 + payments[1].amount))
    expect(ledger["provider_receivable"]).to eq(payments[0].amount) # only the missing one
  end

  it "closes a missing one when a later report has it" do
    payment = pay(shop)
    provider.close_report(faults: [ "missing" ])
    described_class.run
    expect(discrepancies).to eq([ [ "missing", payment.operations.first.uid ] ])
    provider.close_report
    described_class.run
    expect([ discrepancies, Discrepancy.last.note ]).to match([ [], /it is in report/ ])
  end

  it "has patience with what happened while the report was made" do
    Pay.settings.settlement_grace = 60
    pay(shop)
    provider.close_report(faults: [ "missing" ])
    described_class.run
    expect(discrepancies).to eq([])
  end

  it "says so when the provider paid for something that failed here" do
    payment = pay(shop, source: "tok_unsure")
    operation = payment.operations.first
    Settle.call(operation.id, ProviderClient::Result.new(outcome: :failed, ref: nil, code: "x"))
    provider.close_report
    described_class.run
    expect(discrepancies.map(&:first)).to eq([ "failed_here" ])
    expect(ledger["suspense"]).to eq(-1000)
    Settle.call(operation.id, ProviderClient::Result.new(outcome: :succeeded, ref: "prv", code: nil))
    expect(discrepancies.map(&:first)).to eq([ "failed_here", "contradiction" ])
    expect(payment.reload.status).to eq("failed")
  end

  it "goes on where an import stopped, and two imports at once book once" do
    Array.new(5) { pay(shop) }
    report = provider.close_report
    data = JSON.parse(JSON.generate(report))
    allow(Settle).to receive(:call).and_call_original
    calls = 0
    allow(Ledger).to receive(:post).and_wrap_original { |post, *args| (calls += 1) == 3 ? raise(IOError, "the plug") : post.call(*args) }
    expect { described_class.import(data) }.to raise_error(IOError)
    expect([ SettlementLine.count, SettlementReport.first.completed_at ]).to eq([ 2, nil ])
    race(3) { described_class.import(data) }
    expect([ SettlementLine.count, ledger["bank"], ledger["provider_receivable"], discrepancies ]).to eq([ 5, 4950, nil, [] ])
  end
end
