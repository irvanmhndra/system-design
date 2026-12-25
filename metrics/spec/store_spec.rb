require_relative "spec_helper"

RSpec.describe Metrics::Chunk do
  def through(samples)
    chunk = described_class.new
    samples.each { |time, value| chunk.add(time, value) }
    [ chunk.samples, described_class.load(chunk.to_s, chunk.count) ]
  end

  it "gives back exactly what went in" do
    values = [ 0.0, 1.0, -1.0, 0.1, 1e300, 5e-324, Float::INFINITY, -Float::INFINITY, 12.0, 12.0, 12.5, 1.0 / 3, Float::MAX, -0.0 ]
    200.times do
      time = rand(10**12..2 * 10**12)
      samples = Array.new(rand(1..120)) { [ time += [ 15_000, 15_000, 15_000, rand(1..100_000), rand(1..10**10) ].sample, [ values.sample, rand, rand(1000).to_f ].sample ] }
      through(samples).each { |out| expect(out.map { |t, v| [ t, [ v ].pack("G") ] }).to eq(samples.map { |t, v| [ t, [ v ].pack("G") ] }) }
    end
    expect(through([ [ 1, 1.0 ], [ 2, Float::NAN ] ])[1][1][1]).to be_nan
  end

  it "handles neighbours, which differ only in the last bit" do
    samples = [ 0.0, 5e-324, 1e-323, 1.0, 1.0.next_float, 1.0 ].each_with_index.map { |value, n| [ n * 1000, value ] }
    expect(through(samples)).to eq([ samples, samples ])
  end

  it "handles every border of the time sizes" do
    [ -2049, -2048, -257, -256, -65, -64, -1, 0, 1, 63, 64, 255, 256, 2047, 2048 ].each do |change|
      samples = [ [ 0, 1.0 ], [ 5000, 1.0 ], [ 10_000 + change, 1.0 ], [ 20_000, 1.0 ] ]
      expect(through(samples)).to eq([ samples, samples ])
    end
  end

  it "needs two bits for a sample that is like the last" do
    chunk = described_class.new
    120.times { chunk.add(it * 15_000, 5.0) }
    expect(chunk.bytesize).to eq(16 + (4 + 64 + 1 + 118 * 2 + 7) / 8)
  end
end

RSpec.describe Metrics::Store do
  it "finds series by their labels" do
    add(1, "hits", 1, path: "/a", status: "200")
    add(1, "hits", 2, path: "/a", status: "500")
    add(1, "hits", 3, path: "/b", status: "200")
    add(1, "other", 4, path: "/a")
    expect(all("hits", path: "/a").values).to contain_exactly([ [ 1, 1.0 ] ], [ [ 1, 2.0 ] ])
    expect(all("hits", path: %w[/a /b], status: "200").size).to eq(2)
    expect(all("hits", path: "/c")).to eq({})
  end

  it "takes a sample once, and only forwards" do
    expect([ add(5, "hits", 1), add(5, "hits", 1), add(4, "hits", 9), add(6, "hits", 2) ]).to eq([ 1, 0, 0, 1 ])
    expect(all("hits").values).to eq([ [ [ 5, 1.0 ], [ 6, 2.0 ] ] ])
  end

  it "says the same over blocks, memory and restarts" do
    expected = Hash.new { |hash, key| hash[key] = [] }
    random = Random.new(1)
    (0..900).each do |step|
      time = 1000 + step * 1000
      3.times do |series|
        next if random.rand < 0.2

        value = random.rand(5).to_f
        add(time, "m", value, s: series.to_s)
        expected[series.to_s] << [ time, value ]
      end
      store.tidy(time) if step % 50 == 0
      reopen if step % 130 == 7
      next unless step % 90 == 0

      from, to = random.rand(time), time - random.rand(1000)
      wanted = expected.transform_values { |samples| samples.select { |t, _| t.between?(from, to) } }.reject { |_, samples| samples.empty? }
      expect(all("m", from, to).transform_keys { it["s"] }).to eq(wanted)
    end
    expect(store.stats[:blocks]).to be > 5
    expect(store.stats[:in_memory]).to be < 600
  end

  it "loses nothing and doubles nothing when it dies between block and log" do
    200.times { add(1000 * it, "m", it) }
    log = File.binread(File.join(@dir, "head.log"))
    store.tidy(200_000)
    expect(store.stats[:blocks]).to eq(1)
    store.close
    File.binwrite(File.join(@dir, "head.log"), log)
    open_store
    expect(all("m").values[0]).to eq(Array.new(200) { [ 1000 * it, it.to_f ] })
  end

  it "isn't confused when series get other numbers after a restart" do
    add(150_000, "late", 1)
    add(1000, "early", 2)
    store.tidy(160_000) # "early" goes into a block, and is the first one from now on
    reopen
    expect(all("late").values).to eq([ [ [ 150_000, 1.0 ] ] ])
    expect(all("early").values).to eq([ [ [ 1000, 2.0 ] ] ])
  end

  it "cuts off half a record, wherever it ends" do
    add(1, "m", 1)
    add(2, "m", 2)
    path = File.join(@dir, "head.log")
    whole = File.binread(path)
    add(3, "m", 3)
    longer = File.binread(path)
    (whole.bytesize...longer.bytesize).step(7) do |size|
      store.close
      File.binwrite(path, longer.byteslice(0, size))
      open_store
      expect(all("m").values).to eq([ [ [ 1, 1.0 ], [ 2, 2.0 ] ] ])
      add(4, "m", 4)
      reopen
      expect(all("m").values[0].last).to eq([ 4, 4.0 ])
    end
  end

  it "keeps odd numbers in the log" do
    [ Float::NAN, Float::INFINITY, -Float::INFINITY ].each_with_index { |value, n| add(n, "m", value) }
    reopen
    expect(all("m").values[0].map { _1[1].to_s }).to eq(%w[NaN Infinity -Infinity])
  end

  it "throws away what is too old, as whole files" do
    3000.times { |n| add(1000 * n, "m", n) if n % 10 == 0 }
    store.tidy(3_000_000)
    expect(all("m").values[0].first[0]).to be_between(1_900_000, 2_000_000)
    expect(Dir[File.join(@dir, "*.block")].size).to eq(store.stats[:blocks])
  end
end
