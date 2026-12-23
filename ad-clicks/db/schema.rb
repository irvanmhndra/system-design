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

ActiveRecord::Schema[8.1].define(version: 2026_12_23_000001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "ad_clicks", primary_key: ["ad_id", "window_start", "country"], force: :cascade do |t|
    t.bigint "ad_id", null: false
    t.timestamptz "window_start", null: false
    t.string "country", limit: 2, null: false
    t.bigint "clicks", default: 0, null: false
    t.bigint "late_clicks", default: 0, null: false
    t.timestamptz "updated_at", null: false
    t.index ["window_start", "ad_id"], name: "index_ad_clicks_on_window_start_and_ad_id"
  end

  create_table "ads", force: :cascade do |t|
    t.bigint "advertiser_id", null: false
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["advertiser_id"], name: "index_ads_on_advertiser_id"
  end

  create_table "advertisers", force: :cascade do |t|
    t.string "name", null: false
    t.string "api_key_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_key_digest"], name: "index_advertisers_on_api_key_digest", unique: true
  end

  create_table "checkpoints", primary_key: ["consumer", "partition"], force: :cascade do |t|
    t.string "consumer", null: false
    t.integer "partition", null: false
    t.string "position", default: "0-0", null: false
    t.bigint "watermark_ms", default: 0, null: false
    t.string "owner"
    t.timestamptz "lease_until"
    t.timestamptz "updated_at", default: -> { "now()" }, null: false
  end

  create_table "reconciliations", force: :cascade do |t|
    t.timestamptz "from_time", null: false
    t.timestamptz "to_time", null: false
    t.integer "differences", null: false
    t.bigint "clicks_moved", null: false
    t.boolean "fixed", null: false
    t.jsonb "details", default: [], null: false
    t.timestamptz "created_at", default: -> { "now()" }, null: false
  end

  add_foreign_key "ad_clicks", "ads"
  add_foreign_key "ads", "advertisers"
end
