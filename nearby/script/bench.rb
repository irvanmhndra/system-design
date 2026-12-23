# Which index, and how to match? In numbers.
#
#   RAILS_ENV=test bin/rails runner script/bench.rb
RANDOM = Random.new(7)
COUNT = Integer(ENV.fetch("COUNT", 50_000))
CITY = [ -6.2, 106.82 ].freeze

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def spread(meters) = Geo.move(*CITY, *Array.new(2) { Math.sqrt(-2 * Math.log(1 - RANDOM.rand)) * Math.cos(2 * Math::PI * RANDOM.rand) * meters })

PLACES = {
  "even, 100 × 100 km" => -> { Geo.move(*CITY, *Array.new(2) { RANDOM.rand(-50_000.0..50_000.0) }) },
  # One in ten waits at the airport, and nobody knows why a grid needs a thought.
  "a city and its airport" => -> { RANDOM.rand < 0.1 ? Geo.move(CITY[0] + 0.07, CITY[1] - 0.17, *Array.new(2) { RANDOM.rand(-150.0..150.0) }) : spread(8000) }
}.freeze

puts "#{COUNT} drivers, the 10 nearest; microseconds each"
PLACES.each do |name, place|
  puts "\n#{name}\n#{'%-10s %8s %10s %12s %10s' % %w[index move nearest at\ airport fullest]}"
  spots = Array.new(COUNT) { place.call }
  asks = Array.new(200) { place.call }
  airport = Array.new(20) { Geo.move(CITY[0] + 0.07, CITY[1] - 0.17, RANDOM.rand(-150.0..150.0), 0) }
  [ Index::Scan, Index::Grid, Index::Quadtree ].each do |kind|
    index = kind.new
    spots.each_with_index { |spot, id| index.put(id, *spot) }
    moves = Array.new(20_000) { id = RANDOM.rand(COUNT); [ id, *Geo.move(*spots[id], RANDOM.rand(-40.0..40.0), RANDOM.rand(-40.0..40.0)) ] }
    started = now
    moves.each { |move| index.put(*move) }
    move = (now - started) / moves.size
    times = [ asks, airport ].map do |list|
      list = list.first(10) if kind == Index::Scan
      started = now
      list.each { |ask| index.nearest(*ask, 10, within: 8000.0) }
      (now - started) / list.size
    end
    puts "%-10s %8.1f %10.0f %12.0f %10s" % [ kind.name.demodulize, move * 1e6, times[0] * 1e6, times[1] * 1e6, index.respond_to?(:fullest) ? index.fullest : COUNT ]
  end
end

puts "\nIn Redis, #{COUNT} drivers in a city, one client"
Nearby.settings.prefix = "nearby:bench:#{Process.pid}:"
spots = Array.new(COUNT) { spread(8000) }
started = now
spots.each_with_index.each_slice(500) { |list| Locations.move_all(list.map { |spot, id| [ id, *spot, 1, true ] }) }
puts "moves: #{(COUNT / (now - started)).round} a second (500 at a time)"
times = Array.new(300) { spot = spread(8000); started = now; Locations.nearest(*spot, 10, within: 8000); now - started }.sort
puts "nearest 10: median #{(times[150] * 1000).round(1)} ms, 99% within #{(times[297] * 1000).round(1)} ms"
Locations.redis.with { |connection| connection.scan(match: "#{Nearby.settings.prefix}*", count: 1000).to_a }.each_slice(500) { |keys| Locations.redis.call("DEL", *keys) }

puts "\nMatching, average meters to the rider (300 rounds each)"
puts "%-28s %12s %14s %8s" % [ "", "one by one", "all together", "saved" ]
[ [ 10, 100 ], [ 30, 40 ], [ 40, 30 ] ].each do |riders, drivers|
  sums = [ 0.0, 0.0 ]
  served = [ 0, 0 ]
  300.times do
    cars = Array.new(drivers) { spread(1500) }
    costs = riders.times.to_h { |i| spot = spread(1500); [ i, cars.each_with_index.map { |car, j| [ j, Geo.distance(*spot, *car) ] }.min_by(10, &:last).to_h ] }
    taken = Set.new
    greedy = costs.filter_map { |rider, options| pick = options.reject { |car, _| taken.include?(car) }.min_by(&:last); pick && taken.add(pick[0]) && [ rider, pick[0] ] }.to_h
    [ greedy, Assignment.solve(costs) ].each_with_index { |result, i| sums[i] += result.sum { |rider, car| costs[rider][car] }; served[i] += result.size }
  end
  average = sums.zip(served).map { |sum, count| sum / count }
  puts "%-28s %12d %14d %7d%%   served %d and %d of %d" % [ "#{riders} riders, #{drivers} drivers", *average, (1 - average[1] / average[0]) * 100, *served, riders * 300 ]
end
