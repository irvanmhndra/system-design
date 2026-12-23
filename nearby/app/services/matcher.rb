# Once a second: everybody who waits, everybody who is free, and the best way to
# put them together. Waiting that second is what makes "best" possible.
#
# Any number may run. They would do the same work twice, but never harm: what
# counts is decided in Trips.offer.
module Matcher
  BATCH = 200
  CHOICES = 10
  PATIENCE = 50 # meters for a second of waiting

  class << self
    def tick
      Trips.expire_offers
      Trips.give_up
      trips = Trip.where(status: "searching").order(:id).limit(BATCH).to_a
      return 0 if trips.empty?

      asked = Offer.where(trip_id: trips.map(&:id)).pluck(:trip_id, :driver_id).group_by(&:first).transform_values { |rows| rows.map(&:last) }
      found = trips.to_h { |trip| [ trip.id, Locations.nearest(trip.pickup_lat, trip.pickup_lng, CHOICES, within: reach(trip), except: asked.fetch(trip.id, [])) ] }
      Assignment.solve(costs(trips, found)).count do |trip_id, driver_id|
        Trips.offer(trip_id, driver_id, found[trip_id].find { |driver| driver.id == driver_id }.meters)
      end
    end

    # The way, and something for each second that a rider came later than the first.
    # It is the same for all of a rider's drivers, so it doesn't change who goes
    # where, only who has to wait when there aren't enough. By meters alone that
    # would always be the one who lives far out.
    def costs(trips, found)
      first = trips.map(&:created_at).min
      trips.to_h { |trip| [ trip.id, found[trip.id].to_h { |driver| [ driver.id, driver.meters + (trip.created_at - first) * PATIENCE ] } ] }
    end

    # Close by at first. Who waits longer gets drivers from further away.
    def reach(trip) = (2000 + (Time.current - trip.created_at) * 200).clamp(2000, 8000)

    def run
      stop = false
      %w[TERM INT].each { |signal| trap(signal) { stop = true } }
      until stop
        begin
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          offers = tick
          seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          # Too many riders for one matcher, or something it waits for is slow.
          Rails.logger.warn("matcher: a tick took #{seconds.round(2)} s and made #{offers} offers") if seconds > Nearby.settings.tick_seconds
        rescue RedisClient::Error, ActiveRecord::ActiveRecordError => e
          Rails.logger.error("matcher: #{e.class}: #{e.message}")
        end
        sleep Nearby.settings.tick_seconds
      end
    end
  end
end
