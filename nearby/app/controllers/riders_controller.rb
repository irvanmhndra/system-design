class RidersController < ApplicationController
  before_action { authenticate!("rider") }

  # The cars on the map before ordering. No ids and no exact places (about 100 m):
  # otherwise anybody could follow a driver home.
  def nearby
    drivers = Locations.nearest(*place_in_query, 10, within: 3000)
    render json: { drivers: drivers.map { |driver| { lat: driver.lat.round(3), lng: driver.lng.round(3) } } }
  end
end
