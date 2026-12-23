class CreateAdClickTables < ActiveRecord::Migration[8.1]
  def change
    create_table :advertisers do |t|
      t.string :name, null: false
      t.string :api_key_digest, null: false, index: { unique: true } # SHA-256, never the key
      t.timestamps
    end

    create_table :ads do |t|
      t.references :advertiser, null: false, foreign_key: true
      t.string :name, null: false
      t.timestamps
    end

    # One row per ad, window and country: the only thing the dashboards read.
    # A click is never stored here, only counted.
    create_table :ad_clicks, primary_key: %i[ad_id window_start country] do |t|
      t.bigint :ad_id, null: false
      t.timestamptz :window_start, null: false
      t.string :country, null: false, limit: 2
      t.bigint :clicks, null: false, default: 0
      t.bigint :late_clicks, null: false, default: 0 # arrived after the window was final
      t.timestamptz :updated_at, null: false
    end
    add_foreign_key :ad_clicks, :ads
    add_index :ad_clicks, %i[window_start ad_id] # "top ads of the last 5 minutes"

    # How far each consumer got in each partition of the log, and who may move it.
    # Moving it is part of the same transaction as the counts: that's exactly once.
    create_table :checkpoints, primary_key: %i[consumer partition] do |t|
      t.string :consumer, null: false # aggregator or archiver
      t.integer :partition, null: false
      t.string :position, null: false, default: "0-0" # last stream id handled
      t.bigint :watermark_ms, null: false, default: 0 # windows ending before this are final
      t.string :owner
      t.timestamptz :lease_until
      t.timestamptz :updated_at, null: false, default: -> { "now()" }
    end

    create_table :reconciliations do |t|
      t.timestamptz :from_time, null: false
      t.timestamptz :to_time, null: false
      t.integer :differences, null: false
      t.bigint :clicks_moved, null: false
      t.boolean :fixed, null: false
      t.jsonb :details, null: false, default: []
      t.timestamptz :created_at, null: false, default: -> { "now()" }
    end
  end
end
