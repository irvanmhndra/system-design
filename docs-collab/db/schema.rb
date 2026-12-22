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

  create_table "documents", force: :cascade do |t|
    t.bigint "owner_id", null: false
    t.text "title", null: false
    t.text "content", default: "", null: false
    t.integer "revision", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["owner_id"], name: "index_documents_on_owner_id"
  end

  create_table "operations", primary_key: ["document_id", "revision"], force: :cascade do |t|
    t.bigint "document_id", null: false
    t.integer "revision", null: false
    t.bigint "user_id", null: false
    t.uuid "client_id", null: false
    t.integer "seq", null: false
    t.jsonb "ops", null: false
    t.datetime "created_at", null: false
    t.index ["document_id", "client_id", "seq"], name: "index_operations_on_document_id_and_client_id_and_seq", unique: true
  end

  create_table "shares", primary_key: ["document_id", "user_id"], force: :cascade do |t|
    t.bigint "document_id", null: false
    t.bigint "user_id", null: false
    t.text "role", null: false
    t.index ["user_id"], name: "index_shares_on_user_id"
    t.check_constraint "role = ANY (ARRAY['viewer'::text, 'editor'::text])", name: "shares_role"
  end

  create_table "snapshots", primary_key: ["document_id", "revision"], force: :cascade do |t|
    t.bigint "document_id", null: false
    t.integer "revision", null: false
    t.text "content", null: false
  end

  create_table "users", force: :cascade do |t|
    t.text "handle", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["handle"], name: "index_users_on_handle", unique: true
  end

  add_foreign_key "documents", "users", column: "owner_id"
  add_foreign_key "operations", "documents"
  add_foreign_key "operations", "users"
  add_foreign_key "shares", "documents"
  add_foreign_key "shares", "users"
  add_foreign_key "snapshots", "documents"
end
