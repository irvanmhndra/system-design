# The people of the demo. Only for development.
class Simulation
  CENTER = [ -6.2, 106.82 ].freeze # Jakarta
  SPEED = 60.0 # meters a second: a fast city, so that there is something to see
  STEP = 0.5

  def initialize(drivers:)
    # Those from an earlier run may still have a trip; it is over now.
    old = Person.where("name LIKE 'sim %'").select(:id)
    Trip.where(status: Trip::ACTIVE).merge(Trip.where(driver_id: old).or(Trip.where(rider_id: old)))
        .update_all("status = 'cancelled', ended_at = now(), offer_expires_at = NULL")
    @drivers = named("driver", drivers).to_h { |person| [ person.id, { person:, at: somewhere, to: somewhere, decides: {} } ] }
    @riders = named("rider", 60)
  end

  def run
    stop = false
    %w[TERM INT].each { |signal| trap(signal) { stop = true } }
    until stop
      begin
        step
      rescue RedisClient::Error, ActiveRecord::ActiveRecordError => e
        puts "simulation: #{e.class}: #{e.message}"
      end
      sleep STEP
    end
  end

  def step
    trips = Trip.where(driver_id: @drivers.keys, status: Trip::WITH_DRIVER).index_by(&:driver_id)
    @drivers.each { |id, driver| act(driver, trips[id]) }
    number = (Time.now.to_f * 1000).to_i
    Locations.move_all(@drivers.map { |id, driver| [ id, *driver[:at], number, !trips.key?(id) ] })
    Trips.request(@riders.sample, somewhere, somewhere) if rand < 0.4
  end

  private

  def named(role, count)
    have = Person.where(role:).where("name LIKE 'sim %'").order(:id).limit(count).to_a
    have + Array.new(count - have.size) { |i| Person.register(role, "sim #{role} #{have.size + i + 1}").first }
  end

  # More in the middle than at the edge, like a city.
  def somewhere
    angle, meters = rand * 2 * Math::PI, 6000 * rand**1.5
    Geo.move(*CENTER, meters * Math.sin(angle), meters * Math.cos(angle))
  end

  def act(driver, trip)
    case trip&.status
    when "offered"
      # One in ten declines, one in ten doesn't look at the phone.
      choice = (driver[:decides][trip.id] ||= [ Time.now + rand(1.0..3.0), rand ])
      return if Time.now < choice[0] || choice[1] > 0.9

      choice[1] > 0.8 ? Trips.decline(trip.id, driver[:person]) : Trips.accept(trip.id, driver[:person])
    when "accepted"
      Trips.start(trip.id, driver[:person]) if arrive(driver, [ trip.pickup_lat, trip.pickup_lng ])
    when "riding"
      Trips.complete(trip.id, driver[:person]) if arrive(driver, [ trip.dropoff_lat, trip.dropoff_lng ])
    else
      driver[:decides].clear
      driver[:to] = somewhere if arrive(driver, driver[:to], SPEED / 4)
    end
  rescue AppError, ActiveRecord::RecordNotFound
    nil # the rider was faster
  end

  def arrive(driver, target, speed = SPEED)
    meters = Geo.distance(*driver[:at], *target)
    part = [ speed * STEP / [ meters, 0.001 ].max, 1.0 ].min
    driver[:at] = driver[:at].zip(target).map { |from, to| from + (to - from) * part }
    part >= 1.0
  end
end
