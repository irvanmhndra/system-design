# What can happen to a trip. Every change locks its row first and then looks, so
# of two at the same moment (accept and cancel) one comes second and sees it.
module Trips
  class << self
    # A rider has one trip at a time. Asking again, by a second tap or because the
    # answer got lost, returns the one there is. Returns [trip, new?].
    def request(rider, pickup, dropoff)
      3.times do
        current = Trip.find_by(rider_id: rider.id, status: Trip::ACTIVE)
        return [ current, false ] if current

        return [ Trip.create!(rider:, pickup_lat: pickup[0], pickup_lng: pickup[1], dropoff_lat: dropoff[0], dropoff_lng: dropoff[1]), true ]
      rescue ActiveRecord::RecordNotUnique
        next # the other tap was faster
      end
      raise AppError.new("conflict", "try again", :conflict)
    end

    # From the matcher. True when the offer stands. Two matchers may have the same
    # idea about one trip or one driver: the WHERE and the index let one through.
    def offer(trip_id, driver_id, meters)
      made = Trip.transaction do
        changed = Trip.where(id: trip_id, status: "searching")
                      .update_all([ "status = 'offered', driver_id = ?, pickup_meters = ?, offer_expires_at = now() + make_interval(secs => ?), updated_at = now()", driver_id, meters.round, Nearby.settings.offer_seconds ])
        Offer.create!(trip_id:, driver_id:) if changed == 1
        changed == 1
      end
      Locations.hide(driver_id) if made
      made
    rescue ActiveRecord::RecordNotUnique
      # Redis still called them free. (Or they were asked for this trip before.)
      Locations.hide(driver_id) if Trip.current_for(driver_id)
      false
    end

    # A bit too late is fine, as long as nobody else has it: all want this trip.
    def accept(id, driver)
      change(id, driver_id: driver.id) do |trip|
        next if trip.status == "accepted" # the answer got lost, they press again

        must_be!(trip, "offered")
        close_offer(trip, "accepted")
        trip.update!(status: "accepted", accepted_at: Time.current, offer_expires_at: nil)
      end
    end

    # Before or after accepting: the rider goes back to the search, and won't get
    # this driver again.
    def decline(id, driver)
      change(id, driver_id: driver.id) do |trip|
        must_be!(trip, "offered", "accepted")
        gave_up = trip.status == "accepted"
        back_to_search(trip, gave_up ? "cancelled" : "declined")
        # They thought they had one. The search gets its full time again.
        trip.update!(searching_since: Time.current) if gave_up
      end
    end

    def start(id, driver)
      change(id, driver_id: driver.id) do |trip|
        next if trip.status == "riding"

        must_be!(trip, "accepted")
        trip.update!(status: "riding", started_at: Time.current)
      end
    end

    def complete(id, driver)
      change(id, driver_id: driver.id) do |trip|
        next if trip.status == "completed"

        must_be!(trip, "riding")
        trip.update!(status: "completed", ended_at: Time.current)
      end
    end

    def cancel(id, rider)
      change(id, rider_id: rider.id) do |trip|
        next if trip.status == "cancelled"

        must_be!(trip, "searching", "offered", "accepted")
        close_offer(trip, "withdrawn")
        # Whoever was only asked has nothing to do with it any more.
        trip.driver_id = nil if trip.status == "offered"
        trip.update!(status: "cancelled", ended_at: Time.current, offer_expires_at: nil)
      end
    end

    # SKIP LOCKED: what somebody is just answering isn't expired.
    def expire_offers
      Trip.transaction do
        Trip.where(status: "offered").where("offer_expires_at < now()").order(:id).limit(500).lock("FOR UPDATE SKIP LOCKED").each { |trip| back_to_search(trip, "expired") }.size
      end
    end

    def give_up
      Trip.where(status: "searching").where("searching_since < now() - make_interval(secs => ?)", Nearby.settings.search_seconds)
          .update_all("status = 'no_driver', ended_at = now(), updated_at = now()")
    end

    private

    # Somebody else's trip looks like one that doesn't exist.
    def change(id, mine)
      Trip.transaction do
        trip = Trip.lock.find_by!(id:, **mine)
        yield trip
        trip
      end
    end

    def must_be!(trip, *statuses)
      return if statuses.include?(trip.status)

      raise AppError.new("conflict", "the trip is #{trip.status}", :conflict)
    end

    def back_to_search(trip, outcome)
      close_offer(trip, outcome)
      trip.update!(status: "searching", driver_id: nil, pickup_meters: nil, offer_expires_at: nil, accepted_at: nil)
    end

    def close_offer(trip, outcome) = trip.offers.where(driver_id: trip.driver_id, outcome: %w[open accepted]).update_all(outcome:, closed_at: Time.current)
  end
end
