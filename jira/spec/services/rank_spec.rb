require "rails_helper"

RSpec.describe Rank do
  it "finds a rank strictly between any two neighbours, even after many splits" do
    low = Rank.after(nil)
    high = Rank.after(low)
    200.times do
      middle = Rank.between(low, high)
      expect(low).to be < middle
      expect(middle).to be < high
      high = middle # keep splitting the same gap: the worst case
    end
  end

  it "handles the ends of the list" do
    first = Rank.after(nil)
    expect(Rank.between(nil, first)).to be < first
    expect(Rank.between(first, nil)).to be > first
    expect(Rank.after(first)).to be > first
  end

  it "keeps appended ranks short" do
    rank = nil
    1000.times { rank = Rank.after(rank) }
    expect(rank.length).to eq(Rank::WIDTH)
  end

  it "survives random inserts, and Postgres sorts the result the same way as Ruby" do
    ranks = [ Rank.after(nil) ]
    random = Random.new(42)
    500.times do
      index = random.rand(ranks.size + 1)
      rank = Rank.between(index.zero? ? nil : ranks[index - 1], ranks[index])
      ranks.insert(index, rank)
    end
    expect(ranks.uniq.size).to eq(501)
    expect(ranks.sort).to eq(ranks)

    values = ranks.shuffle(random: random).map { |rank| "(#{ActiveRecord::Base.connection.quote(rank)})" }.join(", ")
    sorted = ActiveRecord::Base.connection.select_values(%(SELECT r FROM (VALUES #{values}) AS t(r) ORDER BY r COLLATE "C"))
    expect(sorted).to eq(ranks)
  end

  it "refuses neighbours in the wrong order" do
    expect { Rank.between("b", "a") }.to raise_error(ArgumentError)
    expect { Rank.between("a", "a") }.to raise_error(ArgumentError)
  end
end
