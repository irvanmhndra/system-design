RSpec.describe Rides::City do
  it "asks again, with the same id, for a ride the engine didn't take" do
    asked = []
    engine_down = true
    city = described_class.new(random: Random.new(1), drivers: 0, riders: 1.0, cities: [ "bandung" ],
                               ping: ->(*) { }, leave: ->(*) { }, signal: ->(*) { },
                               start: ->(id, _) { asked << id && (engine_down ? raise(IOError) : { "new" => true }) })
    city.step(0.0, 1.0) # one rider asks; the engine is down
    city.stop_riders
    city.step(1.0, 1.0)
    expect(city.started).to eq([])
    expect(city.busy).to eq(1) # still waiting, so a drain waits for it too

    engine_down = false
    city.step(2.0, 1.0)
    city.step(3.0, 1.0)
    expect(asked.uniq.size).to eq(1)
    expect(city.started).to eq(asked.uniq)
    expect(city.busy).to eq(0)
  end
end
