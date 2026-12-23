require "rails_helper"

RSpec.describe Index do
  let(:random) { Random.new(ENV.fetch("SEED", Random.new_seed).to_i) }

  it "names cells as everybody does" do
    { [ 57.64911, 10.40744 ] => "u4pruy", [ 0, 0 ] => "s00000", [ -90, -180 ] => "000000", [ 90, 179.9999 ] => "zzzzzz", [ 37.7749, -122.4194 ] => "9q8yyk" }.each do |(lat, lng), name|
      expect(Cells.name(*Cells.at(lat, lng))).to eq(name)
    end
  end

  it "agrees with Redis about names" do
    places = Array.new(300) { [ random.rand(-85.0..85.0), random.rand(-180.0..179.99) ] }
    key = "#{Nearby.settings.prefix}names"
    Locations.redis.call("GEOADD", key, *places.each_with_index.flat_map { |(lat, lng), i| [ lng, lat, i ] })
    theirs = Locations.redis.call("GEOHASH", key, *places.each_index.to_a).map { |name| name[0, 6] }
    # Redis rounds places to half a meter, so one right on a line may differ.
    expect(places.map { |place| Cells.name(*Cells.at(*place)) }.zip(theirs).count { |ours, other| ours != other }).to be <= 1, "seed #{random.seed}"
  end

  it "knows distances" do
    expect(Geo.distance(-6.1754, 106.8272, -7.2575, 112.7521)).to be_within(3000).of(664_000) # Jakarta, Surabaya
    expect(Geo.distance(0, 179.9, 0, -179.9)).to be_within(50).of(22_239)
    expect(Geo.distance(0, 0, 0, 180)).to be_within(1).of(Geo::HALF_WAY_ROUND)
  end

  it "covers a circle completely, also at the date line and far north" do
    500.times do
      lat, lng, meters = random.rand(-85.0..85.0), [ random.rand(-180.0..180.0), random.rand(179.99..180.0), random.rand(-180.0..-179.99) ].sample(random:), random.rand(10.0..3000.0)
      cells = Cells.covering(lat, lng, meters)
      20.times do
        # A point on the ball in this direction, by the exact formula.
        angle, bearing = meters * 0.9999 / Geo::RADIUS, random.rand * 2 * Math::PI
        a = Math.asin(Math.sin(lat * Geo::RAD) * Math.cos(angle) + Math.cos(lat * Geo::RAD) * Math.sin(angle) * Math.cos(bearing))
        b = lng * Geo::RAD + Math.atan2(Math.sin(bearing) * Math.sin(angle) * Math.cos(lat * Geo::RAD), Math.cos(angle) - Math.sin(lat * Geo::RAD) * Math.sin(a))
        expect(cells).to include(Cells.at(a / Geo::RAD, (b / Geo::RAD + 540) % 360 - 180)), "#{[ lat, lng, meters, bearing ]} seed #{random.seed}"
      end
    end
  end

  it "never says a box is further away than it is" do
    2000.times do
      south, north = Array.new(2) { random.rand(-90.0..90.0) }.sort
      west, east = Array.new(2) { random.rand(-180.0..180.0) }.sort
      lat, lng = random.rand(-90.0..90.0), random.rand(-180.0..180.0)
      north, east = south + (north - south) * 0.01, west + (east - west) * 0.01 if random.rand < 0.5 # small ones, too
      least = Geo.at_least(lat, lng, south, north, west, east)
      [ south, north ].product([ west, east ]) { |corner| expect(Geo.distance(lat, lng, *corner)).to be >= least - 0.01, "seed #{random.seed}" }
      10.times { expect(Geo.distance(lat, lng, random.rand(south..north), random.rand(west..east))).to be >= least - 0.01, "seed #{random.seed}" }
    end
  end

  # Clouds of places at difficult spots.
  [ [ -6.2, 106.8 ], [ 0.0, 180.0 ], [ 69.6, 18.9 ], [ 0.0, 0.0 ] ].each do |lat, lng|
    it "finds the same as looking at everybody, around #{lat}, #{lng}" do
      all = [ Index::Scan.new, Index::Grid.new, Index::Quadtree.new ]
      place = -> { a, b = Geo.move(lat, lng, *Array.new(2) { random.rand(-1.0..1.0)**3 * 8000 }); [ a, (b + 540) % 360 - 180 ] }
      800.times do |i|
        id = random.rand(300)
        if random.rand < 0.25
          all.each { |index| index.delete(id) }
        else
          spot = place.call
          all.each { |index| index.put(id, *spot) }
        end
        next unless (i % 8).zero?

        from, count, within = place.call, random.rand(1..15), [ 700.0, 5000.0, 50_000.0 ].sample(random:)
        expected, *others = all.map { |index| index.nearest(*from, count, within:) }
        others.each { |result| expect(result.map { |entry| entry[0].round(6) }).to eq(expected.map { |entry| entry[0].round(6) }), "seed #{random.seed}" }
        expect(all.map(&:size).uniq.size).to eq(1)
      end
      expect(all.last.fullest).to be <= Index::Quadtree::FULL
      300.times { |id| all.last.delete(id) }
      expect([ all.last.size, all.last.depth ]).to eq([ 0, 0 ])
    end
  end

  it "keeps a hundred phones in one place" do
    tree = Index::Quadtree.new
    100.times { |id| tree.put(id, -6.2, 106.8) }
    expect(tree.nearest(-6.2, 106.8, 100).size).to eq(100)
    expect(tree.depth).to eq(Index::Quadtree::DEEPEST)
  end
end
