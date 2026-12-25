require_relative "spec_helper"

RSpec.describe Leaderboard::Value do
  it "puts more points first, then who had them first" do
    early, late = Time.utc(2026, 1, 1), Time.utc(2093, 12, 31)
    values = [ described_class.pack(11, late), described_class.pack(10, early), described_class.pack(10, early + 1), described_class.pack(10, late) ]
    expect(values).to eq(values.sort.reverse)
  end

  it "fits into a double and comes back" do
    value = described_class.pack(described_class::MOST, Time.utc(2026))
    expect(value).to be < 2**53
    expect(described_class.points(value.to_f)).to eq(described_class::MOST)
    at = Time.utc(2030, 5, 6, 7, 8, 9)
    expect(described_class.reached_at(described_class.pack(5, at).to_f)).to eq(at)
  end
end

RSpec.describe Leaderboard::Ranks do
  before { ranks.rebuild { } }

  def put(players) = ranks.put(players.map { |player, value| [ "all", player, Leaderboard::Value.pack(value, Time.utc(2026, 2)) ] })

  it "answers the same as sorting everybody" do
    players = Array.new(400) { |n| [ "p#{n}", rand(1..60) ] }.to_h
    put(players)
    sorted = players.sort_by { |name, points| [ -points, name ] }
    expected = sorted.map { |name, points| { rank: players.values.count { _1 > points } + 1, player: name, points: } }
    by_name = expected.to_h { |row| [ row[:player], row ] }

    expect(ranks.top("all", 100)).to eq(expected.first(100))
    expect(ranks.size("all")).to eq(400)
    players.each_key { |name| expect(ranks.rank("all", name)).to eq(by_name[name]) }
    players.keys.sample(60).each do |name|
      rows = ranks.around("all", name, 5)
      better, worse = players.values.count { _1 > players[name] }, players.values.count { _1 <= players[name] } - 1
      expect(rows).to all(satisfy { |row| row == by_name[row[:player]] })
      expect(names(rows)).to include(name)
      expect(rows.map { _1[:points] }).to eq(rows.map { _1[:points] }.sort.reverse)
      expect(rows.size).to eq([ better, 5 ].min + 1 + [ worse, 5 ].min)
    end
    friends = players.keys.sample(30)
    expect(names(ranks.among("all", friends + [ "nobody", friends[0] ]))).to eq(names(expected) & friends)
  end

  it "shows direct neighbours, without a gap" do
    put((1..100).to_h { |n| [ "p#{n}", n ] })
    expect(names(ranks.around("all", "p50", 3))).to eq(%w[p53 p52 p51 p50 p49 p48 p47])
    expect(ranks.around("all", "p100", 2)).to eq([ { rank: 1, player: "p100", points: 100 }, { rank: 2, player: "p99", points: 99 }, { rank: 3, player: "p98", points: 98 } ])
  end

  it "ignores an update that comes late" do
    put("ann" => 20)
    put("ann" => 10)
    expect(ranks.rank("all", "ann")[:points]).to eq(20)
  end

  it "knows nothing about strangers and empty boards" do
    expect(ranks.rank("all", "ann")).to be_nil
    expect(ranks.around("all", "ann", 2)).to be_nil
    expect(ranks.top("all", 10)).to eq([])
  end

  it "forgets days after a while, and never the board of all times" do
    ranks.put([ [ "all", "ann", 1 ], [ "day-2026-12-25", "ann", 1 ] ])
    expirations = redis.call("KEYS", "lbtest:*:*:*").to_h { |key| [ key[/all|day/], redis.call("TTL", key) ] }
    expect(expirations["all"]).to eq(-1)
    expect(expirations["day"]).to be_between(1, 3 * 86_400)
  end
end
