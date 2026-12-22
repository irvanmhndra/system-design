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

  create_table "hosts", force: :cascade do |t|
    t.text "origin", null: false
    t.datetime "next_fetch_at", null: false
    t.float "delay", default: 1.0, null: false
    t.integer "failures", default: 0, null: false
    t.integer "urls_count", default: 0, null: false
    t.text "robots"
    t.datetime "robots_checked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["next_fetch_at"], name: "index_hosts_on_next_fetch_at"
    t.index ["origin"], name: "index_hosts_on_origin", unique: true
  end

  create_table "links", primary_key: ["from_id", "to_id"], force: :cascade do |t|
    t.bigint "from_id", null: false
    t.bigint "to_id", null: false
    t.index ["to_id"], name: "index_links_on_to_id"
  end

  create_table "pages", primary_key: "url_id", force: :cascade do |t|
    t.text "title", null: false
    t.text "text", null: false
    t.text "text_hash", null: false
    t.bigint "simhash"
    t.integer "bands", default: [], null: false, array: true
    t.bigint "duplicate_of_id"
    t.virtual "searchable", type: :tsvector, as: "(setweight(to_tsvector('simple'::regconfig, title), 'A'::\"char\") || setweight(to_tsvector('simple'::regconfig, text), 'B'::\"char\"))", stored: true
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["bands"], name: "index_pages_on_bands", using: :gin
    t.index ["duplicate_of_id"], name: "index_pages_on_duplicate_of_id"
    t.index ["searchable"], name: "index_pages_on_searchable", using: :gin
    t.index ["text_hash"], name: "index_pages_on_text_hash"
  end

  create_table "urls", force: :cascade do |t|
    t.bigint "host_id", null: false
    t.text "url", null: false
    t.text "url_hash", null: false
    t.integer "depth", null: false
    t.text "status", default: "new", null: false
    t.text "reason"
    t.datetime "due_at"
    t.integer "attempts", default: 0, null: false
    t.datetime "fetched_at"
    t.integer "interval_seconds", default: 86400, null: false
    t.text "etag"
    t.text "last_modified"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["host_id", "depth", "id"], name: "index_urls_frontier", where: "(due_at IS NOT NULL)"
    t.index ["url_hash"], name: "index_urls_on_url_hash", unique: true
    t.check_constraint "status = ANY (ARRAY['new'::text, 'fetched'::text, 'redirected'::text, 'skipped'::text, 'gone'::text, 'failed'::text])", name: "urls_status"
  end

  add_foreign_key "links", "urls", column: "from_id"
  add_foreign_key "links", "urls", column: "to_id"
  add_foreign_key "pages", "pages", column: "duplicate_of_id", primary_key: "url_id", on_delete: :nullify
  add_foreign_key "pages", "urls"
  add_foreign_key "urls", "hosts"
end
