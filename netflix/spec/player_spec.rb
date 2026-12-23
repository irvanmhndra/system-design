RSpec.describe Flix::Player do
  # Fetches a file in the time a link of kbps needs, ticking the clock meanwhile.
  def play(player, kbps, steps: 10_000, dt: 0.1)
    steps.times do
      break if player.done?

      if player.wants?
        rate = player.bitrate
        took = Flix::Catalog.kb(rate) * 8.0 / kbps
        (took / dt).ceil.times { player.tick(dt) }
        player.fetched(rate, took)
      else
        player.tick(dt)
      end
    end
    player
  end

  it "starts at the lowest quality, climbs as the buffer grows, and never stalls on a good link" do
    player = play(described_class.new("t001"), 8_000)
    expect(player.bitrates.first).to eq(150)
    expect(player.bitrates.last).to eq(2400)
    expect(player.bitrates).to eq(player.bitrates.sort) # only up: calm
    expect(player.stalls).to eq(0)
    expect(player.startup).to be < 1
    expect(player.watched).to eq(60)
  end

  it "stays below what the link has shown it can carry" do
    player = play(described_class.new("t001"), 1_000)
    expect(player.bitrates.max).to be <= 800
    expect(player.stalls).to eq(0)
  end

  it "stalls when the files come slower than the picture, and counts how long" do
    player = described_class.new("t001")
    player.fetched(150, 0.1)
    player.tick(0.5) # starts
    player.tick(5.0)
    expect([ player.stalls, player.playing? ]).to eq([ 1, false ])
    player.tick(2.0)
    expect(player.stalled_for).to be_within(1e-9).of(2.0)
  end

  it "plays from where it was asked to start, up to where the viewer stops" do
    player = play(described_class.new("t001", from: 10, until_segment: 12), 8_000)
    expect([ player.watched, player.bitrates.size ]).to eq([ 48.0, 2 ])
  end
end
