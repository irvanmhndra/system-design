RSpec.describe Flix::Catalog do
  it "names every title once, and weighs a file by its quality" do
    expect(described_class.all.map { |title| described_class.name(title) }.uniq.size).to eq(121)
    expect(described_class.kb(800)).to eq(400) # 800 kbit/s for 4 s
    expect(described_class.title_kb).to eq(15 * (75 + 200 + 400 + 700 + 1200))
  end

  it "gives each region its own taste, mostly shared" do
    jakarta, medan = %w[jakarta medan].map { |region| described_class.popularity(region) }
    expect(jakarta.values.sum).to be_within(1e-9).of(1)
    top = ->(shares) { shares.max_by(20) { |_, share| share }.map(&:first) }
    expect((top.(jakarta) & top.(medan)).size).to be_between(8, 19)
  end

  it "picks titles as often as they are popular, and as the viewer likes their genre" do
    random = Random.new(1)
    picks = Array.new(20_000) { described_class.pick("jakarta", random) }.tally
    first = described_class.popularity("jakarta").max_by { |_, share| share }
    expect(picks[first[0]] / 20_000.0).to be_within(0.015).of(first[1])

    taste = described_class::GENRES.to_h { |genre| [ genre, genre == "Horror" ? 10.0 : 0.1 ] }
    horror = Array.new(2_000) { described_class.pick("jakarta", random, taste:) }.count { |title| described_class.genre(title) == "Horror" }
    expect(horror).to be > 1_500
  end
end
