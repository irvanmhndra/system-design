require "rails_helper"

RSpec.describe Snowflake do
  it "makes ids that grow over time and decode back to their timestamp" do
    gen = described_class.new
    a = gen.next_id
    b = gen.next_id
    expect(b).to be > a
    expect(described_class.time_of(a)).to be_within(1).of(Time.now.utc)
  end

  it "stays unique across threads" do
    gen = described_class.new
    ids = Array.new(8) { Thread.new { Array.new(2_000) { gen.next_id } } }.flat_map(&:value)
    expect(ids.uniq.size).to eq(16_000)
  end

  it "uses the sequence within one millisecond, then waits for the next" do
    times = [ 1_800_000_000_000 ] * (Snowflake::MAX_SEQUENCE + 1) + [ 1_800_000_000_001 ]
    gen = described_class.new(clock: -> { times.size > 1 ? times.shift : times.first })
    ids = Array.new(Snowflake::MAX_SEQUENCE + 2) { gen.next_id }
    expect(ids).to eq(ids.sort)
    expect(ids.uniq.size).to eq(ids.size)
  end

  it "never goes backwards when the clock does" do
    times = [ 1_800_000_000_500, 1_800_000_000_100 ]
    gen = described_class.new(clock: -> { times.shift || 1_800_000_000_100 })
    expect(gen.next_id).to be < gen.next_id
  end

  it "puts the worker id in the middle bits" do
    expect((described_class.new(worker_id: 5).next_id >> 12) & 0x3ff).to eq(5)
  end
end
