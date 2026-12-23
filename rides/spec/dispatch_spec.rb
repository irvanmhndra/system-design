RSpec.describe Rides::Dispatch do
  subject(:shard) { described_class.new("jakarta-east", journal: Rides::Journal::Memory.new, clock: -> { @now }) }

  before { @now = 100.0 }

  def at(driver, lat, lng, state = "free")
    shard.ping(driver, lat, lng, state)
    shard.poll(driver, state)
  end

  it "finds the nearest free drivers, not the busy, silent or excluded" do
    at("jakarta-1", -6.200, 106.900)
    at("jakarta-2", -6.201, 106.901)
    at("jakarta-3", -6.205, 106.905, "busy")
    at("jakarta-4", -6.210, 106.910)
    at("jakarta-5", -6.300, 107.100) # 23 km away
    expect(shard.nearest(-6.2, 106.9, 4).map { |found| found["driver"] }).to eq(%w[jakarta-1 jakarta-2 jakarta-4])
    expect(shard.nearest(-6.2, 106.9, 4, exclude: [ "jakarta-1" ], limit: 1).map { |found| found["driver"] }).to eq([ "jakarta-2" ])
    @now += described_class::STALE + 0.1
    at("jakarta-4", -6.210, 106.910)
    expect(shard.nearest(-6.2, 106.9, 4).map { |found| found["driver"] }).to eq([ "jakarta-4" ])
  end

  it "files a moving driver under its new cell only" do
    at("jakarta-1", -6.2, 106.9)
    at("jakarta-1", -6.3, 107.0) # 15 km on
    expect(shard.nearest(-6.2, 106.9, 4)).to eq([])
    expect(shard.nearest(-6.3, 107.0, 1).map { |found| found["driver"] }).to eq([ "jakarta-1" ])
  end

  it "forgets a driver that left at once" do
    at("jakarta-1", -6.2, 106.9)
    shard.leave("jakarta-1")
    expect(shard.nearest(-6.2, 106.9, 4)).to eq([])
  end

  it "offers a driver to one trip at a time, until it runs out" do
    at("jakarta-1", -6.2, 106.9)
    expect([ shard.offer("jakarta-1", "a"), shard.offer("jakarta-1", "a"), shard.offer("jakarta-1", "b") ]).to eq([ true, true, false ])
    expect(shard.poll("jakarta-1", "free")).to eq({ "offer" => "a", "assigned" => nil })
    @now += described_class::HOLD + 0.1
    expect(shard.poll("jakarta-1", "free")["offer"]).to be_nil
    expect(shard.offer("jakarta-1", "b")).to be(true)
  end

  it "assigns only while the offer stands, and releases only the trip's own" do
    at("jakarta-1", -6.2, 106.9)
    expect(shard.assign("jakarta-1", "a")).to be(false)
    shard.offer("jakarta-1", "a")
    shard.release("jakarta-1", "b")
    expect([ shard.assign("jakarta-1", "a"), shard.assign("jakarta-1", "a") ]).to eq([ true, true ])
    expect(shard.poll("jakarta-1", "free")).to eq({ "offer" => nil, "assigned" => "a" })
    expect(shard.offer("jakarta-1", "b")).to be(false)
    shard.release("jakarta-1", "b") # a late release of another trip
    expect(shard.poll("jakarta-1", "free")["assigned"]).to eq("a")
    shard.release("jakarta-1", "a")
    expect(shard.offer("jakarta-1", "b")).to be(true)
  end

  it "doesn't offer a driver whose phone says it is busy, or that it never heard from" do
    at("jakarta-1", -6.2, 106.9, "busy")
    expect([ shard.offer("jakarta-1", "a"), shard.offer("jakarta-9", "a") ]).to eq([ false, false ])
  end

  it "keeps a driver's offer when the driver drives into another shard's area" do
    west = described_class.new("jakarta-west", journal: Rides::Journal::Memory.new, clock: -> { @now })
    at("jakarta-1", -6.2, 106.9)
    shard.offer("jakarta-1", "a")
    shard.leave("jakarta-1")
    west.ping("jakarta-1", -6.2, 106.7, "free")
    expect(shard.poll("jakarta-1", "free")["offer"]).to eq("a")
    expect(west.nearest(-6.2, 106.7, 2).map { |found| found["driver"] }).to eq([ "jakarta-1" ])
  end

  it "still knows a trip it assigned after a restart, so asking again gives the same answer" do
    journal = Rides::Journal::Memory.new
    first = described_class.new("bandung", journal:, clock: -> { @now })
    first.ping("bandung-8", -6.9, 107.6, "free")
    first.poll("bandung-8", "free")
    first.offer("bandung-8", "a")
    first.offer("bandung-9", "b") # bandung-9 has not pinged: refused
    first.poll("bandung-7", "free")
    first.offer("bandung-7", "c")
    expect(first.assign("bandung-8", "a")).to be(true) # and this answer is lost on the way
    journal.wait

    again = described_class.new("bandung", journal:, clock: -> { @now })
    expect(again.poll("bandung-8", "busy")).to eq({ "offer" => nil, "assigned" => "a" })
    expect(again.poll("bandung-7", "free")).to eq({ "offer" => "c", "assigned" => nil })
    expect(again.assign("bandung-8", "a")).to be(true)
    expect(again.nearest(-6.9, 107.6, 3)).to eq([]) # where drivers are is not kept: they ping again
  end

  it "turns away what it can't use" do
    expect { shard.handle({ "api" => "ping", "driver" => "x", "lat" => "a", "lng" => 1, "state" => "free" }) }.to raise_error(Rides::Refused)
    expect { shard.handle({ "api" => "ping", "driver" => "x", "lat" => 1, "lng" => 1, "state" => "asleep" }) }.to raise_error(Rides::Refused)
    expect { shard.handle({ "api" => "offer", "driver" => "x y", "trip" => "a" }) }.to raise_error(Rides::Refused)
    expect { shard.handle({ "api" => "nearest", "lat" => 1, "lng" => 1, "rings" => 99, "exclude" => [] }) }.to raise_error(Rides::Refused)
    expect { shard.handle({ "api" => "explode" }) }.to raise_error(Rides::Refused)
  end
end
