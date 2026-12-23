RSpec.describe Flix::Edge do
  let(:room) { 2 * Flix::Catalog.title_kb }

  it "holds whole titles it was given, as many as fit, and serves only those" do
    edge = described_class.new("jakarta-1", region: "jakarta", capacity_kb: room, kbps: 1000)
    expect([ edge.place("t001"), edge.place("t002"), edge.place("t003") ]).to eq([ true, true, false ])
    expect(edge.lookup("t001", 800, 3)).to eq(:hit)
    expect(edge.lookup("t003", 800, 3)).to eq(:miss)
    edge.drop("t001")
    expect(edge.place("t003")).to be(true)
    expect(edge.used_kb).to eq(room)
  end

  it "pulls a missing file from the origin once, however many ask at the same time" do
    edge = described_class.new("jakarta-1", region: "jakarta", capacity_kb: room, kbps: 1000, mode: "pull")
    expect(edge.lookup("t001", 800, 0)).to eq([ :fetch, nil ])
    edge.fetching("t001", 800, 0, :first)
    expect(edge.lookup("t001", 800, 0)).to eq([ :fetch, :first ]) # waits for the first
    edge.fetched("t001", 800, 0)
    expect(edge.lookup("t001", 800, 0)).to eq(:hit)

    alone = described_class.new("jakarta-2", region: "jakarta", capacity_kb: room, kbps: 1000, mode: "pull", coalesce: false)
    alone.fetching("t001", 800, 0, :first)
    expect(alone.lookup("t001", 800, 0)).to eq([ :fetch, nil ])
  end

  it "makes room by forgetting the file used longest ago" do
    edge = described_class.new("jakarta-1", region: "jakarta", capacity_kb: 3 * Flix::Catalog.kb(800), kbps: 1000, mode: "pull")
    (0..2).each { |segment| edge.fetched("t001", 800, segment) }
    edge.lookup("t001", 800, 0) # used again: young
    edge.fetched("t001", 800, 3)
    expect(edge.lookup("t001", 800, 1)).to eq([ :fetch, nil ])
    expect([ 0, 2, 3 ].map { |segment| edge.lookup("t001", 800, segment) }).to all(eq(:hit))
    expect(edge.used_kb).to eq(3 * Flix::Catalog.kb(800))
  end
end
