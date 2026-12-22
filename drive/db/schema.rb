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

  create_table "changes", primary_key: ["user_id", "seq"], force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "seq", null: false
    t.bigint "node_id", null: false
    t.datetime "created_at", null: false
  end

  create_table "chunks", primary_key: "sha256", id: :text, force: :cascade do |t|
    t.integer "size", null: false
    t.datetime "touched_at", null: false
    t.datetime "condemned_at"
    t.datetime "created_at", null: false
    t.index ["touched_at"], name: "index_chunks_on_touched_at"
    t.check_constraint "sha256 ~ '^[0-9a-f]{64}$'::text", name: "chunks_sha256"
  end

  create_table "file_versions", force: :cascade do |t|
    t.bigint "node_id", null: false
    t.integer "number", null: false
    t.bigint "size", null: false
    t.bigint "author_id", null: false
    t.datetime "created_at", null: false
    t.index ["author_id"], name: "index_file_versions_on_author_id"
    t.index ["node_id", "number"], name: "index_file_versions_on_node_id_and_number", unique: true
  end

  create_table "nodes", force: :cascade do |t|
    t.bigint "owner_id", null: false
    t.bigint "parent_id"
    t.text "kind", null: false
    t.text "name", null: false
    t.integer "version", default: 0, null: false
    t.bigint "size", default: 0, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "trashed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "parent_id, lower(name)", name: "index_nodes_unique_name", unique: true, where: "(trashed_at IS NULL)"
    t.index ["id", "owner_id"], name: "index_nodes_on_id_and_owner_id", unique: true
    t.index ["owner_id", "trashed_at"], name: "index_nodes_trash", where: "(trashed_at IS NOT NULL)"
    t.index ["owner_id"], name: "index_nodes_one_root", unique: true, where: "(parent_id IS NULL)"
    t.index ["parent_id", "owner_id"], name: "index_nodes_on_parent_id_and_owner_id"
    t.check_constraint "char_length(name) >= 1 AND char_length(name) <= 255", name: "nodes_name_length"
    t.check_constraint "kind = ANY (ARRAY['folder'::text, 'file'::text])", name: "nodes_kind"
  end

  create_table "shares", force: :cascade do |t|
    t.bigint "node_id", null: false
    t.bigint "user_id", null: false
    t.text "role", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["node_id", "user_id"], name: "index_shares_on_node_id_and_user_id", unique: true
    t.index ["user_id"], name: "index_shares_on_user_id"
    t.check_constraint "role = ANY (ARRAY['viewer'::text, 'editor'::text])", name: "shares_role"
  end

  create_table "uploads", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "parent_id"
    t.bigint "node_id"
    t.text "name"
    t.integer "base_version"
    t.text "on_conflict", default: "fail", null: false
    t.jsonb "manifest", null: false
    t.text "status", default: "pending", null: false
    t.bigint "file_version_id"
    t.text "idempotency_key"
    t.text "request_fingerprint"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_uploads_pending", where: "(status = 'pending'::text)"
    t.index ["file_version_id"], name: "index_uploads_on_file_version_id"
    t.index ["node_id"], name: "index_uploads_on_node_id"
    t.index ["parent_id"], name: "index_uploads_on_parent_id"
    t.index ["user_id", "idempotency_key"], name: "index_uploads_idempotency", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.check_constraint "num_nonnulls(parent_id, node_id) = 1", name: "uploads_one_target"
    t.check_constraint "on_conflict = ANY (ARRAY['fail'::text, 'copy'::text])", name: "uploads_on_conflict"
    t.check_constraint "status = ANY (ARRAY['pending'::text, 'completed'::text, 'expired'::text])", name: "uploads_status"
  end

  create_table "user_chunks", primary_key: ["user_id", "chunk_sha"], force: :cascade do |t|
    t.bigint "user_id", null: false
    t.text "chunk_sha", null: false
    t.index ["chunk_sha"], name: "index_user_chunks_on_chunk_sha"
  end

  create_table "users", force: :cascade do |t|
    t.text "handle", null: false
    t.text "name", null: false
    t.bigint "used_bytes", default: 0, null: false
    t.bigint "quota_bytes", default: 16106127360, null: false
    t.bigint "change_seq", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["handle"], name: "index_users_on_handle", unique: true
    t.check_constraint "used_bytes >= 0", name: "users_used_bytes_positive"
  end

  create_table "version_chunks", primary_key: ["file_version_id", "position"], force: :cascade do |t|
    t.bigint "file_version_id", null: false
    t.integer "position", null: false
    t.text "chunk_sha", null: false
    t.index ["chunk_sha"], name: "index_version_chunks_on_chunk_sha"
  end

  add_foreign_key "changes", "users"
  add_foreign_key "file_versions", "nodes", on_delete: :cascade
  add_foreign_key "file_versions", "users", column: "author_id"
  add_foreign_key "nodes", "nodes", column: ["parent_id", "owner_id"], primary_key: ["id", "owner_id"], on_delete: :cascade
  add_foreign_key "nodes", "users", column: "owner_id"
  add_foreign_key "shares", "nodes", on_delete: :cascade
  add_foreign_key "shares", "users"
  add_foreign_key "uploads", "file_versions", on_delete: :nullify
  add_foreign_key "uploads", "nodes", column: "parent_id", on_delete: :cascade
  add_foreign_key "uploads", "nodes", on_delete: :cascade
  add_foreign_key "uploads", "users"
  add_foreign_key "user_chunks", "chunks", column: "chunk_sha", primary_key: "sha256", on_delete: :cascade
  add_foreign_key "user_chunks", "users"
  add_foreign_key "version_chunks", "chunks", column: "chunk_sha", primary_key: "sha256"
  add_foreign_key "version_chunks", "file_versions", on_delete: :cascade
end
