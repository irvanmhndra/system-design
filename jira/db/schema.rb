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

ActiveRecord::Schema[8.1].define(version: 2026_11_27_000002) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "comments", force: :cascade do |t|
    t.bigint "issue_id", null: false
    t.bigint "author_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["author_id"], name: "index_comments_on_author_id"
    t.index ["issue_id", "id"], name: "index_comments_on_issue_id_and_id"
  end

  create_table "issue_events", force: :cascade do |t|
    t.bigint "issue_id", null: false
    t.bigint "actor_id", null: false
    t.string "kind", null: false
    t.jsonb "data", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "published_at"
    t.index ["actor_id"], name: "index_issue_events_on_actor_id"
    t.index ["id"], name: "index_issue_events_unpublished", where: "(published_at IS NULL)"
    t.index ["issue_id", "id"], name: "index_issue_events_on_issue_id_and_id"
  end

  create_table "issues", force: :cascade do |t|
    t.bigint "project_id", null: false
    t.integer "number", null: false
    t.string "issue_type", default: "task", null: false
    t.string "title", null: false
    t.text "description"
    t.bigint "status_id", null: false
    t.integer "priority", default: 3, null: false
    t.bigint "assignee_id"
    t.bigint "reporter_id", null: false
    t.bigint "sprint_id"
    t.bigint "parent_id"
    t.integer "story_points"
    t.string "rank", null: false, collation: "C"
    t.datetime "resolved_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.virtual "search_vector", type: :tsvector, as: "(setweight(to_tsvector('english'::regconfig, (COALESCE(title, ''::character varying))::text), 'A'::\"char\") || setweight(to_tsvector('english'::regconfig, COALESCE(description, ''::text)), 'B'::\"char\"))", stored: true
    t.string "idempotency_key"
    t.string "request_fingerprint"
    t.index ["assignee_id", "updated_at"], name: "index_issues_on_assignee_id_and_updated_at"
    t.index ["project_id", "created_at", "id"], name: "index_issues_on_project_id_and_created_at_and_id"
    t.index ["project_id", "id"], name: "index_issues_on_project_id_and_id", unique: true
    t.index ["project_id", "number"], name: "index_issues_on_project_id_and_number", unique: true
    t.index ["project_id", "reporter_id", "idempotency_key"], name: "index_issues_idempotency", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["project_id", "status_id"], name: "index_issues_on_project_id_and_status_id"
    t.index ["project_id", "updated_at", "id"], name: "index_issues_on_project_id_and_updated_at_and_id"
    t.index ["reporter_id"], name: "index_issues_on_reporter_id"
    t.index ["search_vector"], name: "index_issues_on_search_vector", using: :gin
    t.index ["sprint_id", "rank"], name: "index_issues_on_sprint_id_and_rank"
    t.check_constraint "char_length(idempotency_key::text) >= 1 AND char_length(idempotency_key::text) <= 255", name: "issues_idempotency_key_length"
    t.check_constraint "issue_type::text = ANY (ARRAY['epic'::character varying, 'story'::character varying, 'task'::character varying, 'bug'::character varying]::text[])", name: "issues_type"
    t.check_constraint "priority >= 1 AND priority <= 5", name: "issues_priority"
    t.check_constraint "story_points IS NULL OR story_points >= 0", name: "issues_story_points"
    t.unique_constraint ["project_id", "rank"], deferrable: :immediate, name: "issues_project_rank_unique"
  end

  create_table "notifications", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "issue_event_id", null: false
    t.datetime "read_at"
    t.datetime "created_at", null: false
    t.index ["issue_event_id"], name: "index_notifications_on_issue_event_id"
    t.index ["user_id", "issue_event_id"], name: "index_notifications_on_user_id_and_issue_event_id", unique: true
    t.index ["user_id", "issue_event_id"], name: "index_notifications_unread", where: "(read_at IS NULL)"
  end

  create_table "organizations", force: :cascade do |t|
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "project_members", force: :cascade do |t|
    t.bigint "project_id", null: false
    t.bigint "user_id", null: false
    t.string "role", default: "member", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "user_id"], name: "index_project_members_on_project_id_and_user_id", unique: true
    t.index ["user_id"], name: "index_project_members_on_user_id"
    t.check_constraint "role::text = ANY (ARRAY['admin'::character varying, 'member'::character varying, 'viewer'::character varying]::text[])", name: "project_members_role"
  end

  create_table "projects", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "key", null: false
    t.string "name", null: false
    t.integer "issue_counter", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "key"], name: "index_projects_on_organization_id_and_key", unique: true
    t.check_constraint "key::text ~ '^[A-Z][A-Z0-9]{1,9}$'::text", name: "projects_key_format"
  end

  create_table "sprints", force: :cascade do |t|
    t.bigint "project_id", null: false
    t.string "name", null: false
    t.string "goal"
    t.string "state", default: "future", null: false
    t.datetime "started_at"
    t.datetime "completed_at"
    t.integer "committed_points"
    t.integer "completed_points"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["project_id", "id"], name: "index_sprints_on_project_id_and_id", unique: true
    t.index ["project_id"], name: "index_sprints_one_active_per_project", unique: true, where: "((state)::text = 'active'::text)"
    t.check_constraint "state::text = ANY (ARRAY['future'::character varying, 'active'::character varying, 'closed'::character varying]::text[])", name: "sprints_state"
  end

  create_table "statuses", force: :cascade do |t|
    t.bigint "project_id", null: false
    t.string "name", null: false
    t.string "category", null: false
    t.integer "position", null: false
    t.index ["project_id", "id"], name: "index_statuses_on_project_id_and_id", unique: true
    t.index ["project_id", "name"], name: "index_statuses_on_project_id_and_name", unique: true
    t.check_constraint "category::text = ANY (ARRAY['todo'::character varying, 'in_progress'::character varying, 'done'::character varying]::text[])", name: "statuses_category"
  end

  create_table "users", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "handle", null: false
    t.string "name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "handle"], name: "index_users_on_organization_id_and_handle", unique: true
  end

  create_table "watchers", force: :cascade do |t|
    t.bigint "issue_id", null: false
    t.bigint "user_id", null: false
    t.datetime "created_at", null: false
    t.index ["issue_id", "user_id"], name: "index_watchers_on_issue_id_and_user_id", unique: true
    t.index ["user_id"], name: "index_watchers_on_user_id"
  end

  create_table "workflow_transitions", force: :cascade do |t|
    t.bigint "project_id", null: false
    t.bigint "from_status_id", null: false
    t.bigint "to_status_id", null: false
    t.index ["from_status_id"], name: "index_workflow_transitions_on_from_status_id"
    t.index ["project_id", "from_status_id", "to_status_id"], name: "index_workflow_transitions_uniqueness", unique: true
    t.index ["to_status_id"], name: "index_workflow_transitions_on_to_status_id"
  end

  add_foreign_key "comments", "issues"
  add_foreign_key "comments", "users", column: "author_id"
  add_foreign_key "issue_events", "issues"
  add_foreign_key "issue_events", "users", column: "actor_id"
  add_foreign_key "issues", "issues", column: ["project_id", "parent_id"], primary_key: ["project_id", "id"], name: "issues_parent_same_project"
  add_foreign_key "issues", "projects"
  add_foreign_key "issues", "sprints", column: ["project_id", "sprint_id"], primary_key: ["project_id", "id"], name: "issues_sprint_same_project"
  add_foreign_key "issues", "statuses", column: ["project_id", "status_id"], primary_key: ["project_id", "id"], name: "issues_status_same_project"
  add_foreign_key "issues", "users", column: "assignee_id"
  add_foreign_key "issues", "users", column: "reporter_id"
  add_foreign_key "notifications", "issue_events"
  add_foreign_key "notifications", "users"
  add_foreign_key "project_members", "projects"
  add_foreign_key "project_members", "users"
  add_foreign_key "projects", "organizations"
  add_foreign_key "sprints", "projects"
  add_foreign_key "statuses", "projects"
  add_foreign_key "users", "organizations"
  add_foreign_key "watchers", "issues"
  add_foreign_key "watchers", "users"
  add_foreign_key "workflow_transitions", "projects"
  add_foreign_key "workflow_transitions", "statuses", column: "from_status_id"
  add_foreign_key "workflow_transitions", "statuses", column: "to_status_id"
end
