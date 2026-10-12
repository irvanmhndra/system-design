# Two demo hotels with 365 nights on sale. Idempotent.
abort "development only" if Rails.env.production?

{
  [ "Hotel Demo Thamrin", "Jakarta" ] => [ [ "Standard", 2, 650_000, 20 ], [ "Deluxe", 2, 950_000, 8 ], [ "Suite", 4, 2_400_000, 2 ] ],
  [ "Villa Demo Ubud", "Bali" ] => [ [ "Garden Villa", 2, 1_500_000, 6 ], [ "Pool Villa", 4, 3_800_000, 1 ] ]
}.each do |(name, city), types|
  hotel = Hotel.find_or_create_by!(name:, city:)
  types.each do |rt_name, capacity, price, total|
    rt = hotel.room_types.find_or_create_by!(name: rt_name) { it.assign_attributes(capacity:, price_per_night: price, total_rooms: total) }
    RoomInventory.open!(rt, from: Date.current, to: Date.current + OpenInventoryJob::WINDOW)
  end
  puts "#{hotel.name} (id #{hotel.id}): #{types.map(&:first).join(", ")}"
end
