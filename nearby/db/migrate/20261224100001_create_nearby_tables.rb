class CreateNearbyTables < ActiveRecord::Migration[8.1]
  def change
    create_table :people do |t|
      t.string :role, null: false
      t.string :name, null: false
      t.string :token_digest, null: false, index: { unique: true }
      t.timestamps
      t.check_constraint "role IN ('rider', 'driver')", name: "people_role"
    end

    create_table :trips do |t|
      t.references :rider, null: false, foreign_key: { to_table: :people }, index: false
      t.references :driver, foreign_key: { to_table: :people }, index: false
      t.string :status, null: false, default: "searching"
      t.float :pickup_lat, null: false
      t.float :pickup_lng, null: false
      t.float :dropoff_lat, null: false
      t.float :dropoff_lng, null: false
      t.integer :pickup_meters # from the driver to the rider, when it was offered
      t.datetime :offer_expires_at
      t.datetime :accepted_at
      t.datetime :started_at
      t.datetime :ended_at
      t.timestamps

      # The heart of it: whatever the code does, a driver has one trip at a time,
      # and an open offer counts as one. A rider has one, too.
      t.index :driver_id, unique: true, where: "status IN ('offered', 'accepted', 'riding')", name: "one_trip_for_each_driver"
      t.index :rider_id, unique: true, where: "status IN ('searching', 'offered', 'accepted', 'riding')", name: "one_trip_for_each_rider"
      t.index :id, where: "status IN ('searching', 'offered')", name: "trips_waiting"
      t.check_constraint "status IN ('searching', 'offered', 'accepted', 'riding', 'completed', 'cancelled', 'no_driver')", name: "trips_status"
      t.check_constraint "(driver_id IS NOT NULL) OR status IN ('searching', 'cancelled', 'no_driver')", name: "trips_driver"
    end

    # Who was asked, and what they said. Nobody is asked twice for the same trip.
    create_table :offers do |t|
      t.references :trip, null: false, foreign_key: true, index: false
      t.references :driver, null: false, foreign_key: { to_table: :people }
      t.string :outcome, null: false, default: "open"
      t.datetime :created_at, null: false
      t.datetime :closed_at
      t.index %i[trip_id driver_id], unique: true
      t.check_constraint "outcome IN ('open', 'accepted', 'declined', 'expired', 'withdrawn', 'cancelled')", name: "offers_outcome"
    end
  end
end
