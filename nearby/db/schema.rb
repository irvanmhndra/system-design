# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_24_200001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "offers", force: :cascade do |t|
    t.bigint "trip_id", null: false
    t.bigint "driver_id", null: false
    t.string "outcome", default: "open", null: false
    t.datetime "created_at", null: false
    t.datetime "closed_at"
    t.index ["driver_id"], name: "index_offers_on_driver_id"
    t.index ["trip_id", "driver_id"], name: "index_offers_on_trip_id_and_driver_id", unique: true
    t.check_constraint "outcome::text = ANY (ARRAY['open'::character varying, 'accepted'::character varying, 'declined'::character varying, 'expired'::character varying, 'withdrawn'::character varying, 'cancelled'::character varying]::text[])", name: "offers_outcome"
  end

  create_table "people", force: :cascade do |t|
    t.string "role", null: false
    t.string "name", null: false
    t.string "token_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token_digest"], name: "index_people_on_token_digest", unique: true
    t.check_constraint "role::text = ANY (ARRAY['rider'::character varying, 'driver'::character varying]::text[])", name: "people_role"
  end

  create_table "trips", force: :cascade do |t|
    t.bigint "rider_id", null: false
    t.bigint "driver_id"
    t.string "status", default: "searching", null: false
    t.float "pickup_lat", null: false
    t.float "pickup_lng", null: false
    t.float "dropoff_lat", null: false
    t.float "dropoff_lng", null: false
    t.integer "pickup_meters"
    t.datetime "offer_expires_at"
    t.datetime "accepted_at"
    t.datetime "started_at"
    t.datetime "ended_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "searching_since", default: -> { "now()" }, null: false
    t.index ["driver_id"], name: "one_trip_for_each_driver", unique: true, where: "((status)::text = ANY ((ARRAY['offered'::character varying, 'accepted'::character varying, 'riding'::character varying])::text[]))"
    t.index ["id"], name: "trips_waiting", where: "((status)::text = ANY ((ARRAY['searching'::character varying, 'offered'::character varying])::text[]))"
    t.index ["rider_id"], name: "one_trip_for_each_rider", unique: true, where: "((status)::text = ANY ((ARRAY['searching'::character varying, 'offered'::character varying, 'accepted'::character varying, 'riding'::character varying])::text[]))"
    t.check_constraint "driver_id IS NOT NULL OR (status::text = ANY (ARRAY['searching'::character varying, 'cancelled'::character varying, 'no_driver'::character varying]::text[]))", name: "trips_driver"
    t.check_constraint "status::text = ANY (ARRAY['searching'::character varying, 'offered'::character varying, 'accepted'::character varying, 'riding'::character varying, 'completed'::character varying, 'cancelled'::character varying, 'no_driver'::character varying]::text[])", name: "trips_status"
  end

  add_foreign_key "offers", "people", column: "driver_id"
  add_foreign_key "offers", "trips"
  add_foreign_key "trips", "people", column: "driver_id"
  add_foreign_key "trips", "people", column: "rider_id"
end
