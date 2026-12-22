class CreateNotificationTables < ActiveRecord::Migration[8.1]
  def change
    # The services that send notifications (billing, auth, ...), not people.
    create_table :clients do |t|
      t.text :name, null: false
      t.text :api_key_digest, null: false, index: { unique: true }
      t.timestamps
    end

    # The people who receive them.
    create_table :users do |t|
      t.text :name, null: false
      t.text :email
      t.text :phone
      t.text :push_token
      t.text :time_zone, null: false, default: "Asia/Jakarta"
      t.integer :quiet_from # hour of the day, 0 to 23, in their time zone
      t.integer :quiet_to
      t.timestamps
      t.check_constraint "(quiet_from IS NULL) = (quiet_to IS NULL)", name: "users_quiet_hours"
      t.check_constraint "quiet_from BETWEEN 0 AND 23 AND quiet_to BETWEEN 0 AND 23 AND quiet_from <> quiet_to", name: "users_quiet_range"
    end

    # Only what differs from the default ("everything on").
    create_table :preferences, primary_key: [ :user_id, :category, :channel ] do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.text :category, null: false
      t.text :channel, null: false
      t.boolean :enabled, null: false
    end

    create_table :templates do |t|
      t.text :key, null: false, index: { unique: true }
      t.text :category, null: false # what the user can switch off, and which rules apply
      t.text :priority, null: false # which queue
      t.text :channels, array: true, null: false
      t.text :subject, null: false
      t.text :body, null: false
      t.integer :ttl_seconds # a login code is useless after 5 minutes: don't send it late
      t.timestamps
      t.check_constraint "category IN ('security', 'transactional', 'marketing')", name: "templates_category"
      t.check_constraint "priority IN ('critical', 'default', 'bulk')", name: "templates_priority"
    end

    # One message to everybody.
    create_table :campaigns do |t|
      t.references :client, null: false, foreign_key: true
      t.references :template, null: false, foreign_key: true
      t.jsonb :data, null: false, default: {}
      t.text :status, null: false, default: "running"
      t.bigint :cursor, null: false, default: 0 # the last user id handled
      t.integer :recipients, null: false, default: 0
      t.timestamps
      t.check_constraint "status IN ('running', 'finished')", name: "campaigns_status"
    end

    # What a client asked for: this template, to this user.
    create_table :notifications do |t|
      t.references :client, null: false, foreign_key: true, index: false
      t.references :user, null: false, foreign_key: true
      t.references :template, null: false, foreign_key: true
      t.references :campaign, foreign_key: true, index: false
      t.jsonb :data, null: false, default: {}
      t.text :idempotency_key
      t.text :request_fingerprint
      t.datetime :created_at, null: false
      t.index [ :client_id, :idempotency_key ], unique: true, where: "idempotency_key IS NOT NULL", name: "index_notifications_idempotency"
      t.index [ :campaign_id, :user_id ], unique: true, where: "campaign_id IS NOT NULL"
    end

    # One notification on one channel. This table is the queue: Redis only gets
    # a copy of what's due right now.
    create_table :deliveries, id: :uuid do |t|
      t.references :notification, null: false, foreign_key: true, index: false
      t.text :channel, null: false
      t.text :priority, null: false
      t.text :status, null: false, default: "pending"
      t.datetime :due_at, null: false    # pending: don't send before this
      t.datetime :expires_at             # don't send after this
      t.datetime :leased_until           # queued, sending: whoever has it is presumed dead after this
      t.integer :claims, null: false, default: 0   # how often a worker took it; only ever goes up
      t.integer :failures, null: false, default: 0 # how often sending failed
      t.text :provider                   # set while we don't know whether this provider got it
      t.text :provider_message_id
      t.text :reason                     # why it was skipped, or the last error
      t.datetime :sent_at
      t.timestamps
      t.index [ :notification_id, :channel ], unique: true
      t.index [ :priority, :due_at ], where: "status = 'pending'", name: "index_deliveries_due"
      t.index :leased_until, where: "status IN ('queued', 'sending')", name: "index_deliveries_leased"
      t.index :updated_at, where: "status = 'dead'", name: "index_deliveries_dead"
      t.check_constraint "status IN ('pending', 'queued', 'sending', 'sent', 'delivered', 'bounced', 'skipped', 'dead')", name: "deliveries_status"
      t.check_constraint "channel IN ('email', 'sms', 'push')", name: "deliveries_channel"
    end

    # The other side of the wire: what the fake providers accepted. Real ones
    # keep this themselves.
    create_table :fake_provider_messages do |t|
      t.text :provider, null: false
      t.text :idempotency_key, null: false
      t.text :recipient, null: false
      t.text :subject, null: false
      t.text :body, null: false
      t.datetime :created_at, null: false
      t.index [ :provider, :idempotency_key ], unique: true
    end
  end
end
