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

  create_table "campaigns", force: :cascade do |t|
    t.bigint "client_id", null: false
    t.bigint "template_id", null: false
    t.jsonb "data", default: {}, null: false
    t.text "status", default: "running", null: false
    t.bigint "cursor", default: 0, null: false
    t.integer "recipients", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["client_id"], name: "index_campaigns_on_client_id"
    t.index ["template_id"], name: "index_campaigns_on_template_id"
    t.check_constraint "status = ANY (ARRAY['running'::text, 'finished'::text])", name: "campaigns_status"
  end

  create_table "clients", force: :cascade do |t|
    t.text "name", null: false
    t.text "api_key_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_key_digest"], name: "index_clients_on_api_key_digest", unique: true
  end

  create_table "deliveries", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.bigint "notification_id", null: false
    t.text "channel", null: false
    t.text "priority", null: false
    t.text "status", default: "pending", null: false
    t.datetime "due_at", null: false
    t.datetime "expires_at"
    t.datetime "leased_until"
    t.integer "claims", default: 0, null: false
    t.integer "failures", default: 0, null: false
    t.text "provider"
    t.text "provider_message_id"
    t.text "reason"
    t.datetime "sent_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["leased_until"], name: "index_deliveries_leased", where: "(status = ANY (ARRAY['queued'::text, 'sending'::text]))"
    t.index ["notification_id", "channel"], name: "index_deliveries_on_notification_id_and_channel", unique: true
    t.index ["priority", "due_at"], name: "index_deliveries_due", where: "(status = 'pending'::text)"
    t.index ["updated_at"], name: "index_deliveries_dead", where: "(status = 'dead'::text)"
    t.check_constraint "channel = ANY (ARRAY['email'::text, 'sms'::text, 'push'::text])", name: "deliveries_channel"
    t.check_constraint "status = ANY (ARRAY['pending'::text, 'queued'::text, 'sending'::text, 'sent'::text, 'delivered'::text, 'bounced'::text, 'skipped'::text, 'dead'::text])", name: "deliveries_status"
  end

  create_table "fake_provider_messages", force: :cascade do |t|
    t.text "provider", null: false
    t.text "idempotency_key", null: false
    t.text "recipient", null: false
    t.text "subject", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.index ["provider", "idempotency_key"], name: "index_fake_provider_messages_on_provider_and_idempotency_key", unique: true
  end

  create_table "notifications", force: :cascade do |t|
    t.bigint "client_id", null: false
    t.bigint "user_id", null: false
    t.bigint "template_id", null: false
    t.bigint "campaign_id"
    t.jsonb "data", default: {}, null: false
    t.text "idempotency_key"
    t.text "request_fingerprint"
    t.datetime "created_at", null: false
    t.index ["campaign_id", "user_id"], name: "index_notifications_on_campaign_id_and_user_id", unique: true, where: "(campaign_id IS NOT NULL)"
    t.index ["client_id", "idempotency_key"], name: "index_notifications_idempotency", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["template_id"], name: "index_notifications_on_template_id"
    t.index ["user_id"], name: "index_notifications_on_user_id"
  end

  create_table "preferences", primary_key: ["user_id", "category", "channel"], force: :cascade do |t|
    t.bigint "user_id", null: false
    t.text "category", null: false
    t.text "channel", null: false
    t.boolean "enabled", null: false
  end

  create_table "templates", force: :cascade do |t|
    t.text "key", null: false
    t.text "category", null: false
    t.text "priority", null: false
    t.text "channels", null: false, array: true
    t.text "subject", null: false
    t.text "body", null: false
    t.integer "ttl_seconds"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_templates_on_key", unique: true
    t.check_constraint "category = ANY (ARRAY['security'::text, 'transactional'::text, 'marketing'::text])", name: "templates_category"
    t.check_constraint "priority = ANY (ARRAY['critical'::text, 'default'::text, 'bulk'::text])", name: "templates_priority"
  end

  create_table "users", force: :cascade do |t|
    t.text "name", null: false
    t.text "email"
    t.text "phone"
    t.text "push_token"
    t.text "time_zone", default: "Asia/Jakarta", null: false
    t.integer "quiet_from"
    t.integer "quiet_to"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.check_constraint "(quiet_from IS NULL) = (quiet_to IS NULL)", name: "users_quiet_hours"
    t.check_constraint "quiet_from >= 0 AND quiet_from <= 23 AND quiet_to >= 0 AND quiet_to <= 23 AND quiet_from <> quiet_to", name: "users_quiet_range"
  end

  add_foreign_key "campaigns", "clients"
  add_foreign_key "campaigns", "templates"
  add_foreign_key "deliveries", "notifications"
  add_foreign_key "notifications", "campaigns"
  add_foreign_key "notifications", "clients"
  add_foreign_key "notifications", "templates"
  add_foreign_key "notifications", "users"
  add_foreign_key "preferences", "users", on_delete: :cascade
end
