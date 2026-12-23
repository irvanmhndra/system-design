RSpec.describe Rides::Check do
  def flow(id, status, driver: "jakarta-1", fare: 9000) = { "id" => id, "closed" => true, "result" => { "status" => status, "driver" => driver, "fare" => fare } }
  def charge(key, amount = 9000) = { "key" => key, "amount" => amount }
  def problems(flows, rides, charges) = described_class.problems(flows, rides, charges)

  it "finds nothing wrong when it all adds up" do
    flows = [ flow("a", "completed"), flow("b", "no_driver", driver: nil), flow("c", "driver_lost", driver: "jakarta-2") ]
    expect(problems(flows, [ [ "jakarta-1", "a", 1, 5 ], [ "jakarta-2", "c", 2, 3 ] ], [ charge("a") ])).to eq([])
  end

  it "finds every way it can go wrong" do
    expect(problems([ flow("a", "completed").merge("closed" => false, "result" => nil) ], [], [])).to eq([ "1 workflows never ended" ])
    expect(problems([ flow("a", "completed"), flow("b", "completed") ], [ [ "jakarta-1", "a", 1, 5 ], [ "jakarta-1", "b", 4, 6 ] ], [ charge("a"), charge("b") ]))
      .to eq([ "jakarta-1 was on a and b at once" ])
    expect(problems([ flow("a", "completed") ], [ [ "jakarta-2", "a", 1, 5 ] ], [ charge("a") ])).to eq([ "a was driven by jakarta-2, but its workflow says jakarta-1" ])
    expect(problems([ flow("a", "completed") ], [], [ charge("a") ])).to eq([ "a was completed, but nobody drove it" ])
    expect(problems([ flow("a", "completed") ], [ [ "jakarta-1", "a", 1, 5 ] ], [])).to eq([ "a was charged 0 times" ])
    expect(problems([ flow("a", "completed") ], [ [ "jakarta-1", "a", 1, 5 ] ], [ charge("a", 1) ])).to eq([ "a was charged 1 instead of 9000" ])
    expect(problems([ flow("a", "no_driver") ], [], [ charge("a") ])).to eq([ "a ended \"no_driver\", but was charged" ])
    expect(problems([], [ [ "jakarta-1", "x", 1, 2 ] ], [ charge("y") ])).to eq([ "jakarta-1 drove x, which no workflow knows", "y was charged, but no workflow knows it" ])
    expect(problems([ flow("a", "completed") ], [ [ "jakarta-1", "a", 1, 2 ], [ "jakarta-1", "a", 3, 4 ] ], [ charge("a") ])).to eq([ "a was driven 2 times" ])
  end
end

RSpec.describe Rides::Wallet do
  subject(:wallet) { described_class.new(Rides::Journal::Disk.new(File.join(@dir, "wallet"), sync: false)) }

  it "charges a key once, and says so when asked again" do
    expect(wallet.charge("trip-1", "rider-1", 9000)).to eq({ "charged" => 9000, "again" => false })
    expect(wallet.charge("trip-1", "rider-1", 9000)).to eq({ "charged" => 9000, "again" => true })
    expect { wallet.charge("trip-1", "rider-1", 100) }.to raise_error(Rides::Refused, /was charged 9000/)
    expect { wallet.charge("trip-2", "rider-1", -5) }.to raise_error(Rides::Refused)
    again = described_class.new(Rides::Journal::Disk.new(File.join(@dir, "wallet"), sync: false))
    expect([ again.charges.size, again.total ]).to eq([ 1, 9000 ])
  end
end
