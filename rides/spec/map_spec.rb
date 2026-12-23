RSpec.describe Rides::Map do
  it "gives every place in a city to that city's shards, and Jakarta's to two" do
    random = Random.new(2)
    counts = Rides::CITIES.keys.to_h { |city| [ city, Array.new(300) { described_class.shard(*described_class.place(city, random)) }.tally ] }
    expect(counts["bandung"].keys).to eq([ "bandung" ])
    expect(counts["surabaya"].keys).to eq([ "surabaya" ])
    expect(counts["jakarta"].keys).to contain_exactly("jakarta-west", "jakarta-east")
    expect(counts["jakarta"].values.min).to be > 100
    expect(described_class.shard(-6.5, 108.5)).to be_nil # between cities
  end

  it "asks both Jakarta shards near the line, and one away from it" do
    expect(described_class.shards_near(-6.2, 106.83, 4)).to contain_exactly("jakarta-west", "jakarta-east")
    expect(described_class.shards_near(-6.2, 106.6, 4)).to eq([ "jakarta-west" ])
    expect(described_class.shards_near(-6.917, 107.61, 10)).to eq([ "bandung" ])
  end

  it "gives a driver one home shard in its own city" do
    homes = Array.new(40) { |i| described_class.home("jakarta-#{i}") }
    expect(homes.tally.keys).to contain_exactly("jakarta-west", "jakarta-east")
    expect(described_class.home("jakarta-7")).to eq(described_class.home("jakarta-7"))
    expect(described_class.home("surabaya-3")).to eq("surabaya")
    expect { described_class.home("medan-1") }.to raise_error(Rides::Refused)
  end

  it "charges by distance, in steps of 500" do
    expect(Rides.fare([ -6.2, 106.83 ], [ -6.2, 106.83 ])).to eq(5000)
    expect(Rides.fare([ -6.2, 106.83 ], [ -6.25, 106.9 ]) % 500).to eq(0)
  end
end
