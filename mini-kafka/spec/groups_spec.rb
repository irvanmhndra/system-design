RSpec.describe MiniKafka::Group do
  # A consumer as the group sees it: it works on what it has until it hears otherwise.
  Reader = Struct.new(:id, :has, :beat, :heard)

  def parts(count) = Array.new(count) { |i| [ "t", i ] }

  def beat(reader, now, all, lost: false)
    before = reader.has
    answer = @group.heartbeat(reader.id, reader.beat += 1, [ "t" ], before, all, now)
    return if lost

    reader.heard = now
    reader.has = answer
  end

  it "shares evenly, and moves little when somebody comes or goes" do
    @group = described_class.new(-10, session: 3)
    a, b, c = %w[a b c].map { |id| Reader.new(id, [], 0, 0) }
    all = parts(7)
    beat(a, 0, all)
    expect(a.has).to eq(all)
    expect(beat(b, 0, all)).to eq([]) # a must let go first
    beat(a, 0.1, all)
    expect(a.has.size).to eq(4)
    beat(b, 0.2, all)
    expect(b.has).to eq([]) # a was told, but didn't say yet that it did
    beat(a, 0.3, all)
    beat(b, 0.4, all)
    expect((a.has + b.has).sort).to eq(all)
    before = [ a.has, b.has ]
    3.times { |i| [ c, a, b ].each { |one| beat(one, 0.5 + i * 0.1, all) } }
    expect([ a, b, c ].map { |one| one.has.size }.sort).to eq([ 2, 2, 3 ])
    expect(a.has - before[0]).to be_empty
    expect(b.has - before[1]).to be_empty
    @group.leave("c")
    [ a, b ].each { |one| beat(one, 1, all) }
    expect((a.has + b.has).sort).to eq(all)
  end

  it "waits for members it doesn't know yet, when it is new" do
    @group = described_class.new(0, session: 3)
    a, b = Reader.new("a", [], 5, 0), Reader.new("b", [ [ "t", 1 ] ], 5, 0)
    beat(a, 1, parts(2))
    expect(a.has).to eq([])
    beat(b, 1, parts(2))
    expect(b.has).to eq([ [ "t", 1 ] ])
    beat(a, 3.1, parts(2))
    expect(a.has).to eq([ [ "t", 0 ] ])
  end

  it "takes from the silent, and doesn't believe them later" do
    @group = described_class.new(-10, session: 3)
    a, b = Reader.new("a", [], 0, 0), Reader.new("b", [], 0, 0)
    beat(a, 0, parts(1))
    beat(b, 2.9, parts(1))
    expect(b.has).to eq([])
    beat(b, 3.1, parts(1))
    expect(b.has).to eq(parts(1))
    expect([ @group.owns?("a", [ "t", 0 ], 3.1), @group.owns?("b", [ "t", 0 ], 3.1) ]).to eq([ false, true ])
    beat(a, 3.2, parts(1))
    expect(a.has).to eq([])
  end

  it "ignores a heartbeat that was overtaken" do
    @group = described_class.new(-10, session: 3)
    @group.heartbeat("a", 2, [ "t" ], [], parts(1), 0)
    @group.heartbeat("a", 3, [ "t" ], parts(1), parts(1), 0)
    @group.heartbeat("a", 1, [ "t" ], [], parts(1), 0)
    expect(@group.owners).to eq({ [ "t", 0 ] => "a" })
  end

  it "gives only what somebody wants" do
    @group = described_class.new(-10, session: 3)
    all = [ [ "x", 0 ], [ "y", 0 ], [ "y", 1 ], [ "z", 0 ] ]
    @group.heartbeat("a", 1, [ "x" ], [], all, 0)
    expect(@group.heartbeat("b", 1, %w[x y], [], all, 0)).to eq([ [ "y", 0 ], [ "y", 1 ] ])
    expect(@group.owners.keys).not_to include([ "z", 0 ])
  end

  it "never gives a partition to two, whatever happens" do
    30.times do |round|
      random = Random.new(RSpec.configuration.seed * 100 + round)
      now = 0.0
      @group = described_class.new(0, session: 3)
      all = parts(random.rand(1..9))
      readers = Array.new(4) { |i| Reader.new("r#{i}", [], 0, 0) }
      300.times do |step|
        now += random.rand * 0.3
        @group = described_class.new(now, session: 3) if random.rand < 0.01 # another coordinator
        all = parts(all.size + 1) if random.rand < 0.01
        reader = readers.sample(random:)
        if now - reader.heard > 3 # it knows by itself that it is out
          reader.has = []
          reader.id += "'"
        end
        beat(reader, now, all, lost: random.rand < 0.2) if random.rand < 0.8
        working = readers.select { |one| now - one.heard <= 3 }.flat_map(&:has)
        expect(working.uniq.size).to eq(working.size), "round #{round}, step #{step}: #{readers}"
      end
      40.times { readers.each { |one| beat(one, now += 0.1, all) } }
      expect(readers.flat_map(&:has).sort).to eq(all)
      expect(readers.map { |one| one.has.size }.minmax.then { |least, most| most - least }).to be <= 1
    end
  end
end
