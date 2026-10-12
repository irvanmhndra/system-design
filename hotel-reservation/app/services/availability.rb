# "Which room types can I book for these dates?" One query for the whole hotel:
# a room type is available if EVERY night is on sale and has enough rooms, so
# what counts is the tightest night: MIN(total - reserved).
module Availability
  def self.for(hotel, check_in:, check_out:, rooms: 1)
    nights = (check_out - check_in).to_i
    stats = RoomInventory
      .where(room_type_id: hotel.room_types.select(:id), date: check_in...check_out)
      .group(:room_type_id)
      .having("COUNT(*) = ?", nights) # every night is on sale
      .pluck(:room_type_id, Arel.sql("MIN(total - reserved)"))
      .to_h

    hotel.room_types.order(:price_per_night).map do |rt|
      left = stats.fetch(rt.id, 0)
      { room_type_id: rt.id, name: rt.name, capacity: rt.capacity, price_per_night: rt.price_per_night,
        rooms_left: left, available: left >= rooms, total_price: rt.price_per_night * nights * rooms }
    end
  end
end
