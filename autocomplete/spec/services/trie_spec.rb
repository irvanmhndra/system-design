require "rails_helper"

RSpec.describe Trie do
  def trie(entries, top: 5) = Trie.new(Trie.build(entries, top:))

  it "finds the best phrases for a prefix, also when it ends in the middle of an edge" do
    t = trie([ [ "news", 5.0 ], [ "new york", 9.0 ], [ "netflix", 3.0 ], [ "new", 1.0 ], [ "zoo", 7.0 ] ], top: 3)
    expect(t.top("ne", 3)).to eq([ [ "new york", 9.0 ], [ "news", 5.0 ], [ "netflix", 3.0 ] ])
    expect(t.top("new", 3).map(&:first)).to eq([ "new york", "news", "new" ])
    expect(t.top("new ", 3).map(&:first)).to eq([ "new york" ])
    expect(t.top("netf", 3).map(&:first)).to eq([ "netflix" ])
    expect(t.top("", 2).map(&:first)).to eq([ "new york", "zoo" ])
    [ "netz", "netflix!", "x", "news " ].each { |nothing| expect(t.top(nothing, 3)).to eq([]) }
  end

  it "breaks ties by text, and works without phrases" do
    expect(trie([ [ "b", 1.0 ], [ "a", 1.0 ], [ "c", 1.0 ] ], top: 2).top("", 9).map(&:first)).to eq(%w[a b])
    expect(trie([]).top("", 5)).to eq([])
    expect(trie([]).top("a", 5)).to eq([])
    expect { trie([ [ "a", 1.0 ], [ "a", 2.0 ] ]) }.to raise_error(ArgumentError)
  end

  it "answers like a search through everything, for random phrases of any script" do
    seed = ENV.fetch("SEED", Random.new_seed).to_i
    random = Random.new(seed)
    20.times do
      entries = random_entries(random, random.rand(1..300))
      t = trie(entries, top: 4)
      prefixes = entries.flat_map { |text, _| (0..text.length).map { |n| text[0, n] } }.uniq + random_entries(random, 50).map(&:first)
      prefixes.each { |prefix| expect(t.top(prefix, 4)).to eq(best(entries, prefix, 4)), "seed #{seed}, prefix #{prefix.inspect}" }
    end
  end

  it "refuses a damaged file" do
    path = File.join(Dir.mktmpdir, "x.trie")
    data = Trie.build([ [ "a", 1.0 ] ], top: 1)
    File.binwrite(path, data)
    sha256 = Digest::SHA256.hexdigest(data)
    expect(Trie.load(path, sha256:).size).to eq(1)
    File.binwrite(path, data.dup.tap { |d| d.setbyte(30, d.getbyte(30) ^ 1) })
    expect { Trie.load(path, sha256:) }.to raise_error(Trie::Corrupt)
  end
end

RSpec.describe Layout do
  it "gives the same answers from any number of shards as from one" do
    seed = ENV.fetch("SEED", Random.new_seed).to_i
    random = Random.new(seed)
    30.times do
      entries = random_entries(random, random.rand(1..80)).sort_by { |text, _| text.b }
      parts = Layout.split(entries, random.rand(1..8))
      expect(parts.flatten(1)).to eq(entries)
      layout = Layout.new(parts.map { |part| part.first&.first })
      tries = parts.map { |part| Trie.new(Trie.build(part, top: 3)) }
      prefixes = entries.flat_map { |text, _| (0..text.length).map { |n| text[0, n] } }.uniq + random_entries(random, 20).map(&:first)
      prefixes.each do |prefix|
        merged = best(layout.for(prefix).flat_map { |shard| tries[shard].top(prefix, 3) }, prefix, 3)
        expect(merged).to eq(best(entries, prefix, 3)), "seed #{seed}, prefix #{prefix.inspect}"
      end
    end
  end

  it "asks only the shards that can know, and splits a popular letter" do
    entries = ("a".."z").flat_map { |c| [ [ "#{c}1", c == "s" ? 500.0 : 1.0 ], [ "#{c}2", c == "s" ? 500.0 : 1.0 ] ] }
    starts = Layout.split(entries, 4).map { |part| part.first&.first }
    expect(starts).to include("s2")
    layout = Layout.new(starts)
    expect(layout.for("s").size).to be >= 2
    expect(layout.for("s2").size).to eq(1)
    expect(layout.for("b").size).to eq(1)
  end
end
