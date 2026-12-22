require "rails_helper"

RSpec.describe Ot do
  it "keeps, inserts and deletes" do
    expect(described_class.apply("hello world", [ 5, ",", -6, " you" ])).to eq("hello, you")
    expect(described_class.apply("", [ "hi" ])).to eq("hi")
    expect(described_class.apply("a🥚b", [ 1, -1, "🐣", 1 ])).to eq("a🐣b")
    expect { described_class.apply("abc", [ 2 ]) }.to raise_error(Ot::Invalid)
  end

  it "keeps both when two people type at the same place" do
    first, second = described_class.transform([ 5, " Ana" ], [ 5, " Budi" ])
    expect(described_class.apply("hello Ana", second)).to eq("hello Ana Budi")
    expect(described_class.apply("hello Budi", first)).to eq("hello Ana Budi")
  end

  it "keeps what someone types inside a part that's being deleted" do
    first, second = described_class.transform([ -5 ], [ 2, "X", 3 ])
    expect(described_class.apply("", second)).to eq("X")
    expect(described_class.apply("heXllo", first)).to eq("X")
  end

  it "ends up the same in either order, for 2,000 random pairs" do
    random = Random.new(1)
    2000.times do
      text = random.rand(30).zero? ? "" : Array.new(random.rand(1..12)) { %w[a b 🥚 é].sample(random:) }.join
      first, second = random_ops(text, random), random_ops(text, random)
      new_first, new_second = described_class.transform(first, second)
      one = described_class.apply(described_class.apply(text, first), new_second)
      other = described_class.apply(described_class.apply(text, second), new_first)
      expect(one).to eq(other), "#{text.inspect} #{first} #{second}"
    end
  end

  it "finds the smallest change between two texts" do
    expect(described_class.diff("hello world", "hello brave world")).to eq([ 6, "brave ", 5 ])
    expect(described_class.diff("aaa", "aa")).to eq([ 2, -1 ])
    expect(described_class.diff("same", "same")).to eq([ 4 ])
  end
end
