RSpec.describe Flix::Steering do
  subject(:steering) { described_class.new(regions, clock: -> { @now }) }

  let(:regions) { { "jakarta-1" => "jakarta", "jakarta-2" => "jakarta", "medan-1" => "medan" } }

  before { @now = 0.0 }

  it "sends a player to a calm edge with the title near it, then farther, then the origin" do
    steering.report("jakarta-1", titles: %w[t001], load: 0.5)
    steering.report("jakarta-2", titles: %w[t001], load: 0.2)
    steering.report("medan-1", titles: %w[t001 t002], load: 0.1)
    expect(steering.sources("t001", "jakarta")).to eq(%w[jakarta-2 jakarta-1 medan-1 origin])
    expect(steering.sources("t002", "jakarta")).to eq(%w[medan-1 origin])
    expect(steering.sources("t003", "jakarta")).to eq(%w[origin])
  end

  it "puts a busy edge after the calm ones, and leaves out one it hasn't heard from" do
    steering.report("jakarta-1", titles: %w[t001], load: 0.95)
    steering.report("jakarta-2", titles: %w[t001], load: 0.3)
    steering.report("medan-1", titles: %w[t001], load: 0.1)
    expect(steering.sources("t001", "jakarta")).to eq(%w[jakarta-2 medan-1 jakarta-1 origin])
    @now = 2.0
    steering.report("jakarta-2", titles: %w[t001], load: 0.3)
    @now = 3.5
    expect(steering.sources("t001", "jakarta")).to eq(%w[jakarta-2 origin])
  end

  it "sends a classic CDN's players to the same edge for a title, by hash" do
    pull = described_class.new(regions, mode: "pull", clock: -> { @now })
    regions.each_key { |name| pull.report(name, titles: [], load: 0.0) }
    first = pull.sources("t001", "jakarta")
    expect(first.first(2)).to match_array(%w[jakarta-1 jakarta-2])
    expect(first.last(2)).to eq(%w[medan-1 origin])
    expect(Array.new(5) { pull.sources("t001", "jakarta") }.uniq).to eq([ first ])
  end

  describe ".plan" do
    let(:expected) do
      shares = Flix::Catalog.titles.each_with_index.to_h { |title, i| [ title, 1.0 / (i + 1) ] }
      total = shares.values.sum
      { "jakarta" => shares.transform_values { |share| share / total }, "medan" => shares.transform_values { |share| share / total } }
    end

    it "puts the most watched on every edge and spreads the rest, so a region holds more titles" do
      split = described_class.plan(regions, expected, capacity_kb: 10 * Flix::Catalog.title_kb)
      copy = described_class.plan(regions, expected, capacity_kb: 10 * Flix::Catalog.title_kb, how: "copy")
      expect(split.values).to all(satisfy { |titles| titles.size == 10 })
      expect(split["jakarta-1"] & split["jakarta-2"]).to eq(expected["jakarta"].select { |_, share| share >= described_class::HEAD }.keys)
      expect((split["jakarta-1"] | split["jakarta-2"]).size).to be > (copy["jakarta-1"] | copy["jakarta-2"]).size
      expect(copy["jakarta-1"]).to eq(copy["jakarta-2"])
      expect(split["medan-1"]).to eq(Flix::Catalog.titles.first(10)) # alone in its region
    end
  end
end
