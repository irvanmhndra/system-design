class DriversController < ApplicationController
  before_action { authenticate!("driver") }

  # The most frequent request of all: every phone, every four seconds. The answer
  # brings the driver's trip or offer along, so they need no second request.
  def location
    lat, lng = place(params, "the location")
    trip = Trip.current_for(person.id)
    # "Free" comes from Postgres each time. If Redis was wrong, it is wrong for four seconds.
    known = begin
      Locations.move(person.id, lat, lng, number, free: trip.nil?)
    rescue RedisClient::Error => e
      Rails.logger.warn("locations: #{e.class}")
      false # they can't be found now, but the trip they are on goes on
    end
    render json: { recorded: known, trip: trip && trip_json(trip) }
  end

  def offline
    lat, lng = place(params, "the location")
    render json: { recorded: Locations.move(person.id, lat, lng, number, free: false), trip: nil }
  end

  private

  def number
    value = params[:number]
    # Lua's numbers are exact up to here.
    invalid!("number must be a whole number that rises with every message") unless value.is_a?(Integer) && value.between?(1, 2**53)
    value
  end
end
