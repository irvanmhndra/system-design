# The view from above, for the page. In a real one nobody has it.
class DemoController < ApplicationController
  before_action { render_error("not_found", "not found", :not_found) unless Nearby.settings.demo }

  def world
    trips = Trip.where(status: Trip::ACTIVE).order(:id).limit(500).pluck(:id, :status, :driver_id, :pickup_lat, :pickup_lng, :dropoff_lat, :dropoff_lng)
    render json: { drivers: Locations.everyone, trips: trips.map { |row| %i[id status driver_id pickup_lat pickup_lng dropoff_lat dropoff_lng].zip(row).to_h } }
  end

  # The same search as the matcher's, with the cells it read.
  def search
    circles = []
    lat, lng = place_in_query
    found = Cells.nearest(lat, lng, 10, within: 8000) do |cells|
      circles << cells.map { |cell| Cells.box(*cell) }
      Locations.send(:read, cells)
    end
    render json: { circles:, drivers: found.map { |meters, id, a, b| { id:, lat: a, lng: b, meters: meters.round } } }
  end
end
