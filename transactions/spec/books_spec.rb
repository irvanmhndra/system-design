RSpec.describe Transactions::Books do
  def balances(changes = {}) = Transactions::ACCOUNTS.to_h { |account| [ account, Transactions::START + changes.fetch(account, 0) ] }
  def problems(transfers, ledger, changes = {}) = described_class.problems(transfers, ledger, balances(changes))
  def transfer(mode, said) = { mode:, from: "A01", to: "A02", amount: 5, said: }

  it "finds nothing wrong with whole transfers" do
    ledger = [ [ "t1~a", "A01", -5 ], [ "t1~a", "A02", 5 ], [ "s1:debit", "A01", -5 ], [ "s1:credit", "A02", 5 ], [ "s2:debit", "A01", -5 ], [ "s2:refund", "A01", 5 ] ]
    transfers = { "t1" => transfer("2pc", "committed"), "t2" => transfer("2pc", "unknown"), "s1" => transfer("saga", "done"), "s2" => transfer("saga", "compensated"), "s3" => transfer("saga", "failed") }
    expect(problems(transfers, ledger, "A01" => -10, "A02" => 10)).to eq([])
  end

  it "finds what is half done, twice, or not what was said" do
    expect(problems({ "t1" => transfer("2pc", "unknown") }, [ [ "t1~a", "A01", -5 ] ], "A01" => -5)).to include(/only in part/)
    expect(problems({ "t1" => transfer("2pc", "committed") }, [ [ "t1~a", "A01", -5 ], [ "t1~a", "A02", 5 ], [ "t1~b", "A01", -5 ], [ "t1~b", "A02", 5 ] ], "A01" => -10, "A02" => 10)).to include("t1 happened 2 times")
    expect(problems({ "t1" => transfer("2pc", "committed") }, [])).to eq([ "t1 was committed, but nothing moved" ])
    expect(problems({ "t1" => transfer("2pc", "aborted") }, [ [ "t1~a", "A01", -5 ], [ "t1~a", "A02", 5 ] ], "A01" => -5, "A02" => 5)).to eq([ "t1 was aborted, but it happened" ])
    expect(problems({ "s1" => transfer("saga", "unknown") }, [ [ "s1:debit", "A01", -5 ] ], "A01" => -5)).to include(/stopped half way/)
    expect(problems({ "s1" => transfer("saga", "done") }, [ [ "s1:debit", "A01", -5 ], [ "s1:refund", "A01", 5 ] ])).to eq([ "saga s1 was done, but it is compensated" ])
    expect(problems({}, [ [ "x~1", "A01", -5 ], [ "x~1", "A02", 5 ] ], "A01" => -5, "A02" => 5)).to eq([ "money moved for x, which nobody asked for" ])
    expect(problems({}, [], "A01" => 1)).to eq([ "A01 has 1001, its ledger says 1000", "30001 in all instead of 30000" ])
    expect(problems({}, [ [ "t~1", "A01", -1001 ], [ "t~1", "A02", 1001 ] ], "A01" => -1001, "A02" => 1001)).to include("A01 is at -1")
  end
end
