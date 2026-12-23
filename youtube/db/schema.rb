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

ActiveRecord::Schema[8.1].define(version: 2026_12_23_100001) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "renditions", force: :cascade do |t|
    t.bigint "video_id", null: false
    t.string "kind", default: "video", null: false
    t.string "name", null: false
    t.integer "width", null: false
    t.integer "height", null: false
    t.string "codecs", null: false
    t.integer "bandwidth"
    t.integer "average_bandwidth"
    t.string "state", default: "pending", null: false
    t.timestamptz "ready_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["video_id", "name"], name: "index_renditions_on_video_id_and_name", unique: true
    t.index ["video_id"], name: "index_renditions_on_video_id"
  end

  create_table "segments", force: :cascade do |t|
    t.bigint "rendition_id", null: false
    t.integer "index", null: false
    t.integer "start_ms", null: false
    t.integer "duration_ms", null: false
    t.integer "bytes", null: false
    t.index ["rendition_id", "index"], name: "index_segments_on_rendition_id_and_index", unique: true
  end

  create_table "task_edges", id: false, force: :cascade do |t|
    t.bigint "task_id", null: false
    t.bigint "depends_on_id", null: false
    t.index ["depends_on_id"], name: "index_task_edges_on_depends_on_id"
    t.index ["task_id", "depends_on_id"], name: "index_task_edges_on_task_id_and_depends_on_id", unique: true
  end

  create_table "tasks", force: :cascade do |t|
    t.bigint "video_id", null: false
    t.string "kind", null: false
    t.string "rendition"
    t.jsonb "args", default: {}, null: false
    t.string "state", null: false
    t.integer "pending_deps", default: 0, null: false
    t.integer "priority", default: 0, null: false
    t.integer "attempts", default: 0, null: false
    t.integer "max_attempts", default: 3, null: false
    t.timestamptz "run_after", default: -> { "now()" }, null: false
    t.string "lease_owner"
    t.timestamptz "lease_until"
    t.string "last_error"
    t.timestamptz "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["lease_until"], name: "index_tasks_running", where: "((state)::text = 'running'::text)"
    t.index ["priority", "id"], name: "index_tasks_ready", where: "((state)::text = 'ready'::text)"
    t.index ["video_id"], name: "index_tasks_on_video_id"
  end

  create_table "uploads", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.string "filename", null: false
    t.bigint "size", null: false
    t.string "sha256", null: false
    t.bigint "offset", default: 0, null: false
    t.string "state", default: "uploading", null: false
    t.string "error"
    t.string "title"
    t.string "visibility", default: "private", null: false
    t.timestamptz "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_uploads_on_expires_at", where: "((state)::text = 'uploading'::text)"
    t.index ["user_id"], name: "index_uploads_on_user_id"
  end

  create_table "users", force: :cascade do |t|
    t.string "name", null: false
    t.string "token_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token_digest"], name: "index_users_on_token_digest", unique: true
  end

  create_table "videos", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "upload_id", null: false
    t.string "title", null: false
    t.text "description", default: "", null: false
    t.string "visibility", default: "private", null: false
    t.string "state", default: "processing", null: false
    t.string "error"
    t.integer "duration_ms"
    t.integer "width"
    t.integer "height"
    t.boolean "has_audio"
    t.bigint "view_count", default: 0, null: false
    t.timestamptz "published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at", "id"], name: "index_videos_feed", where: "(((state)::text = 'ready'::text) AND ((visibility)::text = 'public'::text))"
    t.index ["upload_id"], name: "index_videos_on_upload_id", unique: true
    t.index ["user_id", "created_at", "id"], name: "index_videos_on_user_id_and_created_at_and_id"
    t.index ["user_id"], name: "index_videos_on_user_id"
  end

  create_table "view_flushes", primary_key: "batch_id", id: :uuid, default: nil, force: :cascade do |t|
    t.bigint "video_id", null: false
    t.integer "views", null: false
    t.timestamptz "created_at", default: -> { "now()" }, null: false
  end

  add_foreign_key "renditions", "videos"
  add_foreign_key "segments", "renditions"
  add_foreign_key "task_edges", "tasks"
  add_foreign_key "task_edges", "tasks", column: "depends_on_id"
  add_foreign_key "tasks", "videos"
  add_foreign_key "uploads", "users"
  add_foreign_key "videos", "uploads"
  add_foreign_key "videos", "users"
end
