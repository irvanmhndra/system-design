class HotelsController < ApplicationController
  def index
    hotels = Hotel.includes(:room_types).order(:id)
    hotels = hotels.where(city: params[:city]) if params[:city].present?
    render json: { hotels: hotels.map { hotel_json(it) } }
  end

  def show = render(json: hotel_json(Hotel.includes(:room_types).find(params[:id])))

  # GET /v1/hotels/:id/availability?check_in=2026-11-01&check_out=2026-11-03&rooms=1
  def availability
    check_in, check_out = stay_dates
    rooms = params.fetch(:rooms, 1).to_i.clamp(1, 10)
    render json: { check_in:, check_out:, rooms:, room_types: Availability.for(Hotel.find(params[:id]), check_in:, check_out:, rooms:) }
  end

  private

  def hotel_json(h)
    { id: h.id, name: h.name, city: h.city,
      room_types: h.room_types.sort_by(&:price_per_night).map { it.slice(:id, :name, :capacity, :price_per_night, :total_rooms) } }
  end
end
