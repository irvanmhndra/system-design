class CreateHotelTables < ActiveRecord::Migration[8.1]
  def change
    create_table :hotels do |t|
      t.string :name, null: false
      t.string :city, null: false
      t.timestamps
    end

    create_table :room_types do |t|
      t.references :hotel, null: false, foreign_key: true
      t.string :name, null: false
      t.integer :capacity, null: false # guests per room
      t.bigint :price_per_night, null: false # IDR
      t.integer :total_rooms, null: false
      t.timestamps
    end
    add_check_constraint :room_types, "price_per_night > 0 AND total_rooms >= 0", name: "room_types_valid"

    # THE key table. We don't book a specific room number (#304); we book "one
    # Deluxe room for the night of Oct 20". One row per room type per night:
    # availability = total - reserved. Room numbers are assigned at check-in.
    create_table :room_inventories, primary_key: %i[room_type_id date] do |t|
      t.references :room_type, null: false, foreign_key: true, index: false
      t.date :date, null: false
      t.integer :total, null: false
      t.integer :reserved, null: false, default: 0
    end
    # Last line of defence: even buggy code can't overbook or go negative.
    add_check_constraint :room_inventories, "reserved >= 0 AND reserved <= total", name: "room_inventories_no_overbooking"

    create_table :reservations, id: :uuid do |t|
      t.references :room_type, null: false, foreign_key: true
      t.string :guest_name, null: false
      t.string :guest_email, null: false
      t.date :check_in, null: false
      t.date :check_out, null: false # the morning you leave: nights = check_out - check_in
      t.integer :rooms, null: false
      t.bigint :total_price, null: false # price locked at booking time
      t.string :status, null: false, default: "pending"
      t.string :idempotency_key, null: false
      t.datetime :expires_at # pending reservations release their rooms at this time
      t.datetime :confirmed_at
      t.datetime :cancelled_at
      t.timestamps
    end
    add_index :reservations, :idempotency_key, unique: true # double-click "Book" = one reservation
    add_check_constraint :reservations, "check_out > check_in AND rooms > 0", name: "reservations_dates_valid"
    add_check_constraint :reservations, "status IN ('pending', 'confirmed', 'cancelled', 'expired')", name: "reservations_status_valid"
  end
end
