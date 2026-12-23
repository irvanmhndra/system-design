require "rails_helper"

RSpec.describe Assignment do
  def total(costs, result) = result.sum { |rider, driver| costs[rider].fetch(driver) }

  it "looks at everybody, not at one after the other" do
    costs = { ann: { a: 100, b: 300 }, bob: { a: 200, b: 2000 } }
    expect(described_class.solve(costs)).to eq(ann: :b, bob: :a)
    expect(described_class.greedy(costs)).to eq(ann: :a, bob: :b)
  end

  it "serves as many as possible before it saves meters" do
    expect(described_class.solve(ann: { a: 1, b: 9000 }, bob: { a: 8000 })).to eq(ann: :b, bob: :a)
    expect(described_class.solve(ann: { a: 5 }, bob: { a: 3 }, eve: {})).to eq(bob: :a)
    expect(described_class.solve({})).to eq({})
  end

  it "is as good as trying everything" do
    random = Random.new(ENV.fetch("SEED", Random.new_seed).to_i)
    300.times do
      drivers = (1..random.rand(1..5)).to_a
      costs = (1..random.rand(1..5)).to_h { |rider| [ "r#{rider}", drivers.select { random.rand < 0.6 }.to_h { |driver| [ driver, random.rand(0.0..3000.0) ] } ] }
      best = (drivers + [ nil ] * costs.size).permutation(costs.size).filter_map do |choice|
        pairs = costs.keys.zip(choice).select(&:last)
        [ -pairs.size, pairs.sum { |rider, driver| costs[rider][driver] } ] if pairs.all? { |rider, driver| costs[rider].key?(driver) }
      end.min
      result = described_class.solve(costs)
      expect(result.values.uniq.size).to eq(result.size)
      expect([ -result.size, total(costs, result).round(3) ]).to eq([ best[0], best[1].round(3) ]), "seed #{random.seed}: #{costs}"
    end
  end

  it "serves big groups quickly, too" do
    costs = (1..300).to_h { |rider| [ rider, (1..10).to_h { |i| [ (rider + i) % 300, i * 100.0 + rider ] } ] }
    expect(described_class).not_to receive(:exact)
    result = described_class.solve(costs)
    expect(result.values.uniq.size).to eq(result.size)
    expect(result.size).to be > 200
  end
end
