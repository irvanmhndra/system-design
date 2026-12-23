RSpec.describe Flix::World do
  def run(seconds: 120, arrivals: 3.0, **options) = described_class.new(seed: 3, arrivals:, **options).run(seconds)

  it "serves most bytes from the edges and nobody stalls on an ordinary evening" do
    result = run
    expect(result["plays"]).to be > 900
    expect(result["offload"]).to be > 0.6
    expect([ result["stalls"], result["failovers"], result["misses"] ]).to eq([ 0, 0, 0 ])
    expect(result["startup_p90"]).to be <= 1.0
  end

  it "holds more different titles when the popular ones are shared and the rest spread" do
    expect(run(how: "split")["offload"]).to be > run(how: "copy")["offload"] + 0.03
  end

  it "keeps playing when an edge dies: players move on before their buffer runs out" do
    result = run(chaos: [ [ 40, :kill, "jakarta-1" ] ])
    expect(result["failovers"]).to be > 10
    expect(result["stalls"]).to eq(0)
  end

  it "keeps every edge under its link, where a classic CDN overloads the edge its hash picks" do
    expect(run(arrivals: 4.0)["edge_peak_load"]).to be < 1.0
    expect(run(arrivals: 4.0, mode: "pull")["edge_peak_load"]).to be > 1.2
  end

  it "sends a release-time crowd to the origin once per file, if the edges wait for each other" do
    peak = lambda do |coalesce|
      world = described_class.new(seed: 3, arrivals: 3.0, mode: "pull", origin_kbps: 10_000_000, premiere_at: 130, burst: 300, coalesce:)
      world.run(120) # warm caches first: the crowd should be all there is to see
      world.reset!
      world.run(40)["origin_peak_after_premiere_mbps"]
    end
    expect(peak.(true)).to be < peak.(false) / 2
  end

  it "fills the caches at night, so the new series costs the origin nothing" do
    result = run(premiere_at: 30, burst: 300, seconds: 60)
    expect(result["night_gb"]).to be > 3
    expect(result["plays"]).to be > 300
  end
end
