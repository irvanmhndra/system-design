RSpec.describe Rides::Hex do
  let(:monas) { described_class.cell(-6.1754, 106.8272, 1) }

  it "puts a cell's centre back in the same cell" do
    expect(described_class.cell(*described_class.center(monas), 1)).to eq(monas)
    expect(described_class.km([ -6.1754, 106.8272 ], described_class.center(monas))).to be <= described_class::SIZES[1]
  end

  it "has six neighbours, all equally far away" do
    distances = described_class.neighbors(monas).map { |cell| described_class.km(described_class.center(monas), described_class.center(cell)).round(6) }
    expect(distances.uniq).to eq([ (described_class::SIZES[1] * Math.sqrt(3)).round(6) ])
    expect(described_class.neighbors(monas).map { |cell| described_class.steps(monas, cell) }.uniq).to eq([ 1 ])
  end

  it "counts the cells around one: 1, 7, 19, 37" do
    expect((0..3).map { |k| described_class.disk(monas, k).size }).to eq([ 1, 7, 19, 37 ])
    expect(described_class.disk(monas, 3).map { |cell| described_class.steps(monas, cell) }.max).to eq(3)
  end

  it "finds every point's cell, wherever it lies in it" do
    random = Random.new(1)
    1000.times do
      point = [ -6.1754 + random.rand * 0.05, 106.8272 + random.rand * 0.05 ]
      cell = described_class.cell(*point, 1)
      nearest = described_class.disk(cell, 1).min_by { |other| described_class.km(point, described_class.center(other)) }
      expect(nearest).to eq(cell)
    end
  end
end
