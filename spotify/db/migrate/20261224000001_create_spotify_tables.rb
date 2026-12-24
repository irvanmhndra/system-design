class CreateSpotifyTables < ActiveRecord::Migration[8.1]
  def change
    # Who gets paid: a label or a distributor. Many artists, one holder.
    create_table :rights_holders do |t|
      t.text :name, null: false, index: { unique: true }
      t.timestamps
    end

    create_table :artists do |t|
      t.references :rights_holder, null: false, foreign_key: true
      t.text :name, null: false
      t.text :genre, null: false
      t.timestamps
    end

    create_table :tracks do |t|
      t.references :artist, null: false, foreign_key: true
      t.text :title, null: false
      t.text :genre, null: false
      t.integer :duration_ms, null: false
      t.date :released_on, null: false, index: true
      t.timestamps
    end
    add_check_constraint :tracks, "duration_ms > 0", name: "tracks_duration_positive"

    create_table :users do |t|
      t.text :name, null: false
      # Genres picked when signing up: the only taste we know of a new user.
      t.text :genres, array: true, null: false, default: []
      t.text :token_digest, null: false, index: { unique: true }
      t.timestamps
    end

    # One row per time a track was played, as the app reported it. The app sends
    # its own id with every play, so a batch sent twice (no answer, offline
    # queue sent again) is stored once.
    create_table :plays do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.uuid :event_id, null: false
      t.references :track, null: false, foreign_key: true
      t.datetime :started_at, null: false
      t.integer :ms_played, null: false
      t.text :reason, null: false
      t.datetime :received_at, null: false, default: -> { "now()" }
      # Set by the monthly settlement, in the same transaction as the statement:
      # a play belongs to exactly one statement, or to none yet.
      t.bigint :statement_id
      t.boolean :counted
      t.text :not_counted_because
    end
    add_index :plays, %i[user_id event_id], unique: true
    add_index :plays, %i[user_id started_at]
    add_index :plays, :started_at, where: "statement_id IS NULL", name: "plays_unsettled"
    add_check_constraint :plays, "ms_played BETWEEN 0 AND 86400000", name: "plays_ms_played_range"
    add_check_constraint :plays, "reason IN ('finished', 'skipped', 'stopped')", name: "plays_reason"

    create_table :statements do |t|
      t.date :month, null: false, index: { unique: true }
      t.integer :subscribers, null: false
      t.bigint :pool_idr, null: false
      t.bigint :streams, null: false
      t.bigint :late_streams, null: false
      t.jsonb :not_counted, null: false, default: {}
      t.timestamps
    end
    add_foreign_key :plays, :statements

    create_table :statement_lines, primary_key: %i[statement_id rights_holder_id] do |t|
      t.references :statement, null: false, foreign_key: true, index: false
      t.references :rights_holder, null: false, foreign_key: true
      t.bigint :streams, null: false
      t.bigint :amount_idr, null: false
      # The same money split per listener instead of per stream, for comparison.
      t.bigint :user_centric_idr, null: false
    end

    # One row per weekly Discover Weekly build. Readers serve the newest week
    # whose build finished, so a half-built week is never shown.
    create_table :recommendation_runs, id: false do |t|
      t.date :week, primary_key: true
      t.text :status, null: false, default: "building"
      t.bigint :next_user_id, null: false, default: 0
      t.integer :neighbors, null: false, default: 0
      t.integer :playlists, null: false, default: 0
      t.datetime :finished_at
      t.timestamps
    end
    add_check_constraint :recommendation_runs, "status IN ('building', 'done')", name: "runs_status"

    create_table :track_neighbors, primary_key: %i[week track_id neighbor_id] do |t|
      t.date :week, null: false
      t.bigint :track_id, null: false
      t.bigint :neighbor_id, null: false
      t.float :similarity, null: false
    end

    create_table :discover_weekly, primary_key: %i[week user_id position] do |t|
      t.date :week, null: false
      t.bigint :user_id, null: false
      t.integer :position, null: false
      t.references :track, null: false, foreign_key: true
      t.text :because, null: false
    end
    add_foreign_key :discover_weekly, :users
    add_foreign_key :discover_weekly, :recommendation_runs, column: :week, primary_key: :week, on_delete: :cascade
    add_foreign_key :track_neighbors, :recommendation_runs, column: :week, primary_key: :week, on_delete: :cascade
  end
end
