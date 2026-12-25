require_relative "spec_helper"

RSpec.describe Ids::Snowflake do
  let(:clock) { Helpers::Clock.new }
  let(:snowflake) { described_class.new(5, window: wide, clock:, pause: clock.pause) }

  it "says when and by whom an id was made" do
    snowflake.next_id
    expect(Ids::Layout.unpack(snowflake.next_id)).to eq(time: clock.now, worker: 5, sequence: 1)
  end

  it "never repeats itself and always counts up, also beyond 4096 in one millisecond" do
    started = clock.now
    ids = snowflake.next_ids(10_000)
    expect(ids.uniq.size).to eq(10_000)
    expect(ids).to eq(ids.sort)
    expect(ids.map { |id| Ids::Layout.unpack(id)[:time] - started }.tally).to eq(0 => 4096, 1 => 4096, 2 => 1808)
  end

  it "starts at sequence 0 in a new millisecond" do
    snowflake.next_ids(3)
    clock.now += 1
    expect(Ids::Layout.unpack(snowflake.next_id)[:sequence]).to eq(0)
  end

  it "stays in the last millisecond when the clock goes back a bit" do
    first = snowflake.next_id
    clock.now -= 10
    expect(snowflake.next_id).to eq(first + 1)
  end

  it "waits for the clock when it went back and the sequence is used up" do
    before = snowflake.next_ids(4096).last
    clock.now -= 5
    expect(snowflake.next_id).to be > before
    expect(clock.now).to be > Ids::Layout.unpack(before)[:time]
  end

  it "refuses when the clock goes back a lot, and goes on when it is right again" do
    first = snowflake.next_id
    clock.now -= 11
    expect { snowflake.next_id }.to raise_error(Ids::ClockBehind, /11 ms/)
    clock.now += 11
    expect(snowflake.next_id).to eq(first + 1)
  end

  it "only writes times of its lease" do
    now = clock.now
    snowflake = described_class.new(1, window: [ now, now + 5 ], clock:)
    expect { snowflake.next_id }.to raise_error(Ids::OutsideLease)
    clock.now = now + 1
    expect(snowflake.next_id).to be_positive
    clock.now = now + 5
    expect(snowflake.next_id).to be_positive
    clock.now = now + 6
    expect { snowflake.next_id }.to raise_error(Ids::OutsideLease)
  end

  it "isn't changed by a refusal: outside the lease" do
    now = clock.now
    snowflake = described_class.new(1, window: [ 0, now ], clock:)
    ids = snowflake.next_ids(5)
    clock.now = now + 1
    expect { snowflake.next_id }.to raise_error(Ids::OutsideLease)
    clock.now = now
    expect(ids).not_to include(snowflake.next_id)
  end

  it "isn't changed by a refusal: a broken clock when the sequence is used up" do
    readings = Array.new(4097, clock.now) + [ clock.now - 50 ] + Array.new(2, clock.now) + [ clock.now + 1 ]
    snowflake = described_class.new(1, window: wide, clock: -> { readings.shift }, pause: ->(_) { })
    ids = snowflake.next_ids(4096)
    expect { snowflake.next_id }.to raise_error(Ids::ClockBehind)
    id = snowflake.next_id
    expect(Ids::Layout.unpack(id)[:worker]).to eq(1)
    expect(ids).not_to include(id)
  end

  it "is safe for many threads" do
    snowflake = described_class.new(1, window: wide)
    ids = Array.new(8) { Thread.new { Array.new(5000) { snowflake.next_id } } }.flat_map(&:value)
    expect(ids.uniq.size).to eq(40_000)
  end

  it "fits into a signed bigint until the last day" do
    expect(Ids::Layout.pack(Ids::Layout::LAST_TIME, 1023, 4095)).to eq(2**63 - 1)
  end

  it "makes a time into a range of ids" do
    id = snowflake.next_id
    expect(id).to be_between(Ids::Layout.first_at(clock.now), Ids::Layout.first_at(clock.now + 1) - 1)
  end
end
