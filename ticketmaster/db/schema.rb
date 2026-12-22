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

ActiveRecord::Schema[8.1].define(version: 2026_12_22_000001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "events", force: :cascade do |t|
    t.text "name", null: false
    t.datetime "on_sale_at", null: false
    t.integer "max_per_user", default: 4, null: false
    t.integer "shoppers", default: 100, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "fake_charges", force: :cascade do |t|
    t.text "idempotency_key", null: false
    t.integer "amount_cents", null: false
    t.text "status", null: false
    t.datetime "created_at", null: false
    t.index ["idempotency_key"], name: "index_fake_charges_on_idempotency_key", unique: true
  end

  create_table "orders", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "user_id", null: false
    t.text "status", default: "pending", null: false
    t.integer "quantity", null: false
    t.integer "total_cents", default: 0, null: false
    t.datetime "expires_at", null: false
    t.integer "payment_attempt", default: 0, null: false
    t.datetime "paid_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "user_id"], name: "index_orders_one_open", unique: true, where: "(status = ANY (ARRAY['pending'::text, 'paying'::text]))"
    t.index ["event_id"], name: "index_orders_on_event_id"
    t.index ["expires_at"], name: "index_orders_unpaid", where: "(status = 'pending'::text)"
    t.index ["updated_at"], name: "index_orders_unsettled", where: "(status = 'paying'::text)"
    t.index ["user_id"], name: "index_orders_on_user_id"
    t.check_constraint "status = ANY (ARRAY['pending'::text, 'paying'::text, 'paid'::text, 'expired'::text, 'cancelled'::text])", name: "orders_status"
  end

  create_table "seats", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.text "section", null: false
    t.integer "row", null: false
    t.integer "number", null: false
    t.integer "price_cents", null: false
    t.text "status", default: "available", null: false
    t.uuid "order_id"
    t.datetime "held_until"
    t.index ["event_id", "section", "row", "number"], name: "index_seats_on_event_id_and_section_and_row_and_number", unique: true
    t.index ["order_id"], name: "index_seats_on_order_id"
    t.check_constraint "(status = 'available'::text) = (order_id IS NULL)", name: "seats_order"
    t.check_constraint "price_cents > 0", name: "seats_price"
    t.check_constraint "status = ANY (ARRAY['available'::text, 'held'::text, 'sold'::text])", name: "seats_status"
  end

  create_table "users", force: :cascade do |t|
    t.text "handle", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["handle"], name: "index_users_on_handle", unique: true
  end

  add_foreign_key "orders", "events"
  add_foreign_key "orders", "users"
  add_foreign_key "seats", "events"
  add_foreign_key "seats", "orders"
end
