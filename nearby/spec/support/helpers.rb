module NearbyHelpers
  HERE = [ -6.2, 106.8 ].freeze

  def person(role, name = role) = Person.register(role, name).first
  def rider = person("rider")

  # A driver some meters north and east of HERE.
  def driver_at(north, east, free: true)
    person("driver").tap { |driver| move(driver, north, east, free:) }
  end

  def move(driver, north, east, free: true)
    @number = (@number || 0) + 1
    Locations.move(driver.id, *Geo.move(*HERE, north, east), @number, free:)
  end

  def trip_at(north = 0, east = 0, by: rider) = Trips.request(by, Geo.move(*HERE, north, east), HERE).first

  def near(count = 10, within: 5000, **) = Locations.nearest(*HERE, count, within:, **).map(&:id)

  # N threads released at the same moment. Errors are results, too.
  def race(count)
    ready, go = Queue.new, Queue.new
    threads = Array.new(count) do |i|
      Thread.new do
        ready << true
        go.pop
        ActiveRecord::Base.connection_pool.with_connection { yield(i) }
      rescue AppError, ActiveRecord::RecordNotFound => e
        e
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end

  # What must be true whatever happened.
  def check_books
    expect(Trip.where(status: Trip::WITH_DRIVER).group(:driver_id).count.values).to all(eq(1))
    Trip.find_each do |trip|
      open = trip.offers.where(outcome: "open").pluck(:driver_id)
      expect(open).to eq(trip.status == "offered" ? [ trip.driver_id ] : []), "trip #{trip.id} #{trip.status}: #{open}"
      taken = trip.offers.where(outcome: "accepted").pluck(:driver_id)
      expect(taken).to eq(trip.status.in?(%w[accepted riding completed]) ? [ trip.driver_id ] : []), "trip #{trip.id} #{trip.status}: #{taken}"
    end
  end
end

RSpec.configure do |config|
  config.include NearbyHelpers
  defaults = nil
  config.before(:suite) do
    defaults = Nearby.settings.dup
    defaults.prefix += "#{Process.pid}:"
    defaults.demo = false
  end
  config.before do
    Nearby.settings = defaults.dup
    ActiveRecord::Base.connection.execute("TRUNCATE people, trips, offers RESTART IDENTITY")
  end
  config.after do
    check_books
    redis = RedisClient.new(url: defaults.redis_url)
    redis.scan(match: "#{defaults.prefix}*", count: 1000).to_a.each_slice(500) { |keys| redis.call("DEL", *keys) }
    redis.close
  end
end
