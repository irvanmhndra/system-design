require_relative "spec_helper"

RSpec.describe Metrics::Query do
  it "makes a rate out of a counter, also when it begins again" do
    [ 0, 10, 20, 5, 15 ].each_with_index { |value, n| add(n * 10_000, "hits", value) }
    expect(query(metric: "hits", fn: "rate").at(store, 40_000)).to eq({} => 35 / 40.0)
    expect(query(metric: "hits", fn: "rate", window: 5).at(store, 40_000)).to eq({})
  end

  it "adds rates and not counters, so a restart is no hole" do
    { "a" => [ 100, 110, 120 ], "b" => [ 500, 0, 10 ] }.each { |server, values| values.each_with_index { |value, n| add(n * 10_000, "hits", value, server:, job: "web") } }
    expect(query(metric: "hits", fn: "rate", agg: "sum", by: [ "job" ]).at(store, 20_000)).to eq({ "job" => "web" } => 1.5)
  end

  it "puts series together by labels" do
    add(0, "disk", 10, host: "a", mount: "/")
    add(0, "disk", 30, host: "a", mount: "/data")
    add(0, "disk", 50, host: "b", mount: "/")
    expect(query(metric: "disk", agg: "max", by: [ "host" ]).at(store, 0)).to eq({ "host" => "a" } => 30.0, { "host" => "b" } => 50.0)
    expect(query(metric: "disk", agg: "avg").at(store, 0)).to eq({} => 30.0)
    expect(query(metric: "disk", agg: "count").at(store, 0)).to eq({} => 3.0)
    expect(query(metric: "disk", where: { "mount" => "/data" }).at(store, 0)).to eq({ "host" => "a", "mount" => "/data" } => 30.0)
  end

  it "answers a range like many single questions" do
    100.times { |n| add(n * 5000, "load", (n * 7) % 13, host: "a") if n % 9 != 0 }
    %w[last avg max min rate].each do |fn|
      asked = query(metric: "load", fn:, window: 20)
      single = (100_000..400_000).step(15_000).filter_map { |time| asked.at(store, time).values[0]&.then { [ time, it ] } }
      expect(asked.range(store, 100_000, 400_000, 15).values).to eq([ single ])
    end
    expect { query(metric: "load").range(store, 0, 10_000_000, 1) }.to raise_error(Metrics::Invalid)
  end

  it "calculates a quantile over all servers, and not an average of quantiles" do
    counts = { "fast" => [ 990, 1000, 1000 ], "slow" => [ 0, 10, 100 ] }
    counts.each { |server, up_to| %w[0.1 1 +Inf].zip(up_to) { |le, count| [ 0, 10_000 ].each { |time| add(time, "seconds_bucket", time.zero? ? 0 : count, server:, le:) } } }
    p50 = query(metric: "seconds", quantile: 0.5).at(store, 10_000).values[0]
    expect(p50).to be_within(1e-9).of(0.1 * 550 / 990)
    expect(query(metric: "seconds", quantile: 0.99).at(store, 10_000)).to eq({} => 1.0) # 1089 of 1100 is beyond the last bound
    expect(query(metric: "seconds", quantile: 0.5, by: [ "server" ]).at(store, 10_000).values[1]).to eq(1.0)
  end

  it "refuses nonsense" do
    [ { "metric" => "a", "fn" => "x" }, { "metric" => "a", "agg" => "x" }, { "metric" => "a", "window" => 0 }, { "metric" => "a", "quantile" => 2 }, { "metric" => 1 }, { "x" => 1 }, [], { "metric" => "a", "by" => "x" } ].each do |json|
      expect { described_class.parse(json) }.to raise_error(Metrics::Invalid)
    end
  end
end

RSpec.describe Metrics::Text do
  it "reads what it writes" do
    labels = { "path" => "/a\"b\\c\nd,e}", "x" => "" }
    expect(described_class.parse(described_class.line("hits", labels, 5))).to eq([ [ labels.merge("__name__" => "hits"), 5.0 ] ])
    expect(described_class.parse("# HELP a b\n\nup 1\nx{a=\"1\",} +Inf\n")).to eq([ [ { "__name__" => "up" }, 1.0 ], [ { "a" => "1", "__name__" => "x" }, Float::INFINITY ] ])
  end

  it "refuses what it can't read" do
    [ "a b c", "a{b} 1", "a{b=\"c} 1", "a x", "1a 1", "\xff 1" ].each { |text| expect { described_class.parse(text) }.to raise_error(Metrics::Invalid) }
  end
end
