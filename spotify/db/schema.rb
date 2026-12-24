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

ActiveRecord::Schema[8.1].define(version: 2026_12_24_000001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "artists", force: :cascade do |t|
    t.bigint "rights_holder_id", null: false
    t.text "name", null: false
    t.text "genre", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["rights_holder_id"], name: "index_artists_on_rights_holder_id"
  end

  create_table "discover_weekly", primary_key: ["week", "user_id", "position"], force: :cascade do |t|
    t.date "week", null: false
    t.bigint "user_id", null: false
    t.integer "position", null: false
    t.bigint "track_id", null: false
    t.text "because", null: false
    t.index ["track_id"], name: "index_discover_weekly_on_track_id"
  end

  create_table "plays", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.uuid "event_id", null: false
    t.bigint "track_id", null: false
    t.datetime "started_at", null: false
    t.integer "ms_played", null: false
    t.text "reason", null: false
    t.datetime "received_at", default: -> { "now()" }, null: false
    t.bigint "statement_id"
    t.boolean "counted"
    t.text "not_counted_because"
    t.index ["started_at"], name: "plays_unsettled", where: "(statement_id IS NULL)"
    t.index ["track_id"], name: "index_plays_on_track_id"
    t.index ["user_id", "event_id"], name: "index_plays_on_user_id_and_event_id", unique: true
    t.index ["user_id", "started_at"], name: "index_plays_on_user_id_and_started_at"
    t.check_constraint "ms_played >= 0 AND ms_played <= 86400000", name: "plays_ms_played_range"
    t.check_constraint "reason = ANY (ARRAY['finished'::text, 'skipped'::text, 'stopped'::text])", name: "plays_reason"
  end

  create_table "recommendation_runs", primary_key: "week", id: :date, force: :cascade do |t|
    t.text "status", default: "building", null: false
    t.bigint "next_user_id", default: 0, null: false
    t.integer "neighbors", default: 0, null: false
    t.integer "playlists", default: 0, null: false
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.check_constraint "status = ANY (ARRAY['building'::text, 'done'::text])", name: "runs_status"
  end

  create_table "rights_holders", force: :cascade do |t|
    t.text "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_rights_holders_on_name", unique: true
  end

  create_table "statement_lines", primary_key: ["statement_id", "rights_holder_id"], force: :cascade do |t|
    t.bigint "statement_id", null: false
    t.bigint "rights_holder_id", null: false
    t.bigint "streams", null: false
    t.bigint "amount_idr", null: false
    t.bigint "user_centric_idr", null: false
    t.index ["rights_holder_id"], name: "index_statement_lines_on_rights_holder_id"
  end

  create_table "statements", force: :cascade do |t|
    t.date "month", null: false
    t.integer "subscribers", null: false
    t.bigint "pool_idr", null: false
    t.bigint "streams", null: false
    t.bigint "late_streams", null: false
    t.jsonb "not_counted", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["month"], name: "index_statements_on_month", unique: true
  end

  create_table "track_neighbors", primary_key: ["week", "track_id", "neighbor_id"], force: :cascade do |t|
    t.date "week", null: false
    t.bigint "track_id", null: false
    t.bigint "neighbor_id", null: false
    t.float "similarity", null: false
  end

  create_table "tracks", force: :cascade do |t|
    t.bigint "artist_id", null: false
    t.text "title", null: false
    t.text "genre", null: false
    t.integer "duration_ms", null: false
    t.date "released_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["artist_id"], name: "index_tracks_on_artist_id"
    t.index ["released_on"], name: "index_tracks_on_released_on"
    t.check_constraint "duration_ms > 0", name: "tracks_duration_positive"
  end

  create_table "users", force: :cascade do |t|
    t.text "name", null: false
    t.text "genres", default: [], null: false, array: true
    t.text "token_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token_digest"], name: "index_users_on_token_digest", unique: true
  end

  add_foreign_key "artists", "rights_holders"
  add_foreign_key "discover_weekly", "recommendation_runs", column: "week", primary_key: "week", on_delete: :cascade
  add_foreign_key "discover_weekly", "tracks"
  add_foreign_key "discover_weekly", "users"
  add_foreign_key "plays", "statements"
  add_foreign_key "plays", "tracks"
  add_foreign_key "plays", "users"
  add_foreign_key "statement_lines", "rights_holders"
  add_foreign_key "statement_lines", "statements"
  add_foreign_key "track_neighbors", "recommendation_runs", column: "week", primary_key: "week", on_delete: :cascade
  add_foreign_key "tracks", "artists"
end
