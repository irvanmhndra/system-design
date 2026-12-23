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

ActiveRecord::Schema[8.1].define(version: 2026_12_23_200001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "blocked_terms", force: :cascade do |t|
    t.text "term", null: false
    t.datetime "created_at", default: -> { "now()" }, null: false
    t.index ["term"], name: "index_blocked_terms_on_term", unique: true
  end

  create_table "count_batches", primary_key: "batch_id", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", default: -> { "now()" }, null: false
    t.index ["created_at"], name: "index_count_batches_on_created_at"
  end

  create_table "nodes", force: :cascade do |t|
    t.text "address", null: false
    t.integer "shard", null: false
    t.bigint "versions", default: [], null: false, array: true
    t.text "error"
    t.datetime "seen_at", null: false
    t.index ["address"], name: "index_nodes_on_address", unique: true
  end

  create_table "phrase_counts", primary_key: ["phrase_id", "hour"], force: :cascade do |t|
    t.bigint "phrase_id", null: false
    t.datetime "hour", null: false
    t.bigint "count", null: false
    t.bigint "people", null: false
    t.index ["hour"], name: "index_phrase_counts_on_hour"
  end

  create_table "phrases", force: :cascade do |t|
    t.text "text", null: false
    t.datetime "created_at", default: -> { "now()" }, null: false
    t.index ["text"], name: "index_phrases_on_text", unique: true
  end

  create_table "serving", force: :cascade do |t|
    t.bigint "active_id"
    t.bigint "previous_id"
    t.bigint "target_id"
    t.datetime "target_since"
    t.boolean "pinned", default: false, null: false
    t.boolean "build_requested", default: false, null: false
    t.index ["active_id"], name: "index_serving_on_active_id"
    t.index ["previous_id"], name: "index_serving_on_previous_id"
    t.index ["target_id"], name: "index_serving_on_target_id"
    t.check_constraint "id = 1", name: "serving_one_row"
  end

  create_table "snapshots", force: :cascade do |t|
    t.text "state", default: "building", null: false
    t.text "error"
    t.bigint "phrases"
    t.jsonb "shards", default: [], null: false
    t.datetime "created_at", default: -> { "now()" }, null: false
    t.datetime "ready_at"
    t.check_constraint "state = ANY (ARRAY['building'::text, 'ready'::text, 'rejected'::text, 'failed'::text, 'deleted'::text])", name: "snapshots_state"
  end

  add_foreign_key "phrase_counts", "phrases", on_delete: :cascade
  add_foreign_key "serving", "snapshots", column: "active_id"
  add_foreign_key "serving", "snapshots", column: "previous_id"
  add_foreign_key "serving", "snapshots", column: "target_id"
end
