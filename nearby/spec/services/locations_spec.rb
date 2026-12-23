require "rails_helper"

RSpec.describe Locations do
  it "finds free drivers, nearest first" do
    far, near_one, middle = driver_at(3000, 0), driver_at(0, 90), driver_at(-900, 900)
    driver_at(10, 10, free: false)
    driver_at(9000, 0)
    expect(near).to eq([ near_one.id, middle.id, far.id ])
    expect(near(2)).to eq([ near_one.id, middle.id ])
    expect(near(except: [ near_one.id ])).to eq([ middle.id, far.id ])
    expect(near(within: 1000)).to eq([ near_one.id ])
  end

  it "keeps a driver in one cell, wherever they go" do
    driver = driver_at(0, 0)
    [ [ 3000, 0 ], [ 3000, 3000 ], [ 0, 0 ], [ 5, 5 ] ].each { |spot| move(driver, *spot) }
    expect(near).to eq([ driver.id ])
    expect(described_class.redis.call("KEYS", "#{Nearby.settings.prefix}cell:*").size).to eq(1)
    move(driver, 10, 10, free: false)
    expect(near).to eq([])
    move(driver, 10, 10)
    described_class.hide(driver.id)
    expect(near).to eq([])
    expect(described_class.find([ driver.id ])[driver.id].lat).to be_within(0.001).of(-6.2)
  end

  it "ignores a message that was overtaken" do
    driver = person("driver")
    expect(described_class.move(driver.id, -6.2, 106.8, 5, free: true)).to be(true)
    expect(described_class.move(driver.id, -6.3, 106.8, 4, free: true)).to be(false)
    expect(described_class.move(driver.id, -6.3, 106.8, 5, free: true)).to be(false)
    expect(near).to eq([ driver.id ])
  end

  it "forgets drivers who don't write any more, also when others stay in the cell" do
    Nearby.settings.fresh_seconds = 1
    gone, there = driver_at(0, 50), driver_at(0, 60)
    sleep 1.1
    move(there, 0, 60)
    sleep 1
    move(there, 0, 60)
    expect(near).to eq([ there.id ])
    key = described_class.redis.call("KEYS", "#{Nearby.settings.prefix}cell:*").first
    expect(described_class.redis.call("HKEYS", key)).to eq([ there.id.to_s ])
    expect(described_class.redis.call("TTL", key)).to be_between(1, 4)
    move(gone, 0, 50)
    expect(near).to eq([ gone.id, there.id ])
  end

  it "never loses or doubles a driver while many move" do
    drivers = Array.new(12) { person("driver").id }
    race(6) { |i| 150.times { |n| described_class.move(drivers[(i + n) % 12], *Geo.move(*NearbyHelpers::HERE, rand(-2000..2000), rand(-2000..2000)), rand(1..10**9), free: rand < 0.8) } }
    drivers.each { |id| described_class.move(id, *NearbyHelpers::HERE, 10**10, free: true) }
    expect(near(100).sort).to eq(drivers)
    expect(described_class.redis.call("KEYS", "#{Nearby.settings.prefix}cell:*").size).to eq(1)
  end
end
