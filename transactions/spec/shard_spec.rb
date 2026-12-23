RSpec.describe Transactions::Shard do
  let(:journal) { Transactions::Journal::Memory.new }
  let(:shard) { described_class.new(0, 3, journal, clock: -> { @time ||= 0 }) }

  def again = described_class.new(0, 3, journal, clock: -> { @time ||= 0 })

  it "holds its accounts" do
    expect(shard.balances.keys).to eq(%w[A00 A03 A06 A09 A12 A15 A18 A21 A24 A27])
    expect(shard.status["closed"]).to eq(%w[A27])
  end

  it "promises, keeps the accounts locked, and then does it" do
    expect(shard.prepare("t1~a", [ [ "A00", -300 ], [ "A03", 300 ] ])).to eq({ "vote" => "yes", "balances" => { "A00" => 1000, "A03" => 1000 } })
    expect(shard.prepare("t2~a", [ [ "A03", -1 ] ])).to eq({ "vote" => "no", "reason" => "A03 is held by another transaction" })
    expect { shard.step("s:debit", "A00", -1) }.to raise_error(Transactions::Refused, /held by t1~a/)
    expect(shard.prepare("t1~a", [ [ "A00", -300 ], [ "A03", 300 ] ])["vote"]).to eq("yes") # asked twice
    shard.commit("t1~a")
    shard.commit("t1~a")
    expect(shard.balances.values_at("A00", "A03")).to eq([ 700, 1300 ])
    expect(shard.ledger).to eq([ [ "t1~a", "A00", -300 ], [ "t1~a", "A03", 300 ] ])
    expect(shard.prepare("t2~b", [ [ "A03", -1 ] ])["vote"]).to eq("yes")
    expect { shard.abort("t1~a") }.to raise_error(Transactions::Refused, /committed/)
  end

  it "lets an older transaction wait for a younger one, and a younger one die" do
    shard.prepare("t~mid", [ [ "A00", -1 ] ], born: 20.0)
    expect(shard.prepare("t~old", [ [ "A00", -1 ] ], born: 10.0)).to eq({ "vote" => "wait", "reason" => "A00 is held by a younger transaction" })
    expect(shard.prepare("t~young", [ [ "A00", -1 ] ], born: 30.0)).to include("vote" => "no")
    expect(shard.prepare("t~young", [ [ "A00", -1 ] ], born: 30.0)).to include("vote" => "no") # and stays dead
    expect(shard.refuse("t~old", "waited too long")).to eq({ "vote" => "no", "reason" => "waited too long" })
    shard.abort("t~mid")
    expect(shard.prepare("t~old", [ [ "A00", -1 ] ], born: 10.0)).to include("vote" => "no") # it was refused
    journal.wait
    expect(again.prepare("t~new", [ [ "A00", -1 ] ], born: 5.0)["vote"]).to eq("yes")
  end

  it "says no to what it can't do" do
    expect(shard.prepare("t~1", [ [ "A00", -1001 ] ])).to include("reason" => "A00 has too little")
    expect(shard.prepare("t~2", [ [ "A27", 5 ] ])).to include("reason" => "A27 is closed")
    expect(shard.prepare("t~3", [ [ "A27", -5 ] ])["vote"]).to eq("yes") # money may leave a closed account
    expect(shard.prepare("t~4", [ [ "A00", -600 ], [ "A00", -600 ] ])).to include("reason" => "A00 has too little")
    [ [], [ [ "A01", 1 ] ], [ [ "A00", 1.5 ] ], [ [ "A00" ] ], "x" ].each do |ops|
      expect { shard.prepare("t~5", ops) }.to raise_error(Transactions::Refused, /pairs/)
    end
    expect { shard.prepare("t 6", [ [ "A00", 1 ] ]) }.to raise_error(Transactions::Refused, /a name/)
    expect { shard.commit("t~9") }.to raise_error(Transactions::Refused, /wasn't prepared/)
  end

  it "says no to a prepare that comes after the abort" do
    shard.abort("t~late")
    expect(shard.prepare("t~late", [ [ "A00", -1 ] ])).to include("vote" => "no")
    expect(shard.status["locks"]).to eq({})
  end

  it "keeps its promises through a crash, and nothing more" do
    shard.prepare("t~1", [ [ "A00", -100 ] ])
    shard.prepare("t~2", [ [ "A03", -100 ] ])
    journal.wait
    shard.prepare("t~3", [ [ "A06", -100 ] ]) # never synced
    shard.prepare("audit~1", [ [ "A09", 0 ] ])
    journal.crash!
    @time = 5
    replayed = again
    @time = 9 # waiting since the restart
    expect(replayed.status["locks"]).to eq({ "A00" => "t~1", "A03" => "t~2" })
    expect(replayed.in_doubt(2)).to eq(%w[t~1 t~2])
    replayed.commit("t~1")
    replayed.abort("t~2")
    expect(replayed.balances.values_at("A00", "A03")).to eq([ 900, 1000 ])
    expect(again.balances.values_at("A00", "A03")).to eq([ 900, 1000 ])
  end

  it "reads without writing anything down" do
    expect(shard.prepare("audit~1", [ [ "A00", 0 ], [ "A03", 0 ] ])["balances"]).to eq({ "A00" => 1000, "A03" => 1000 })
    expect(shard.status["locks"].keys).to eq(%w[A00 A03])
    shard.abort("audit~1")
    expect([ shard.status["locks"], journal.records.size ]).to eq([ {}, 1 ])
  end

  it "does a saga's step once, and gives back even to a closed account" do
    expect(shard.step("s:debit", "A00", -400)).to eq({ "ok" => true })
    expect(shard.step("s:debit", "A00", -400)).to eq({ "ok" => true })
    expect(shard.balances["A00"]).to eq(600)
    expect(shard.step("s2:debit", "A00", -601)).to eq({ "ok" => false, "reason" => "A00 has too little" })
    expect(shard.step("s3:credit", "A27", 5)).to eq({ "ok" => false, "reason" => "A27 is closed" })
    expect(shard.step("s3:refund", "A27", 5, compensation: true)).to eq({ "ok" => true })
    journal.wait
    expect(again.step("s2:debit", "A00", -1)).to eq({ "ok" => false, "reason" => "A00 has too little" }) # the same answer after a restart
    expect { shard.step("s:x", "A00", 0) }.to raise_error(Transactions::Refused, /a step/)
  end
end
