class CreateListeningTables < ActiveRecord::Migration[8.1]
  def change
    enable_extension "pg_trgm"

    # The encoded files of a track: one per quality. The bytes live in object
    # storage (here: a folder), the rows say where and how big.
    create_table :audio_files, primary_key: %i[track_id kbps] do |t|
      t.references :track, null: false, foreign_key: true, index: false
      t.integer :kbps, null: false
      t.bigint :bytes, null: false
      t.string :key, null: false, index: { unique: true }
      t.check_constraint "kbps IN (96, 160, 320)", name: "audio_files_kbps"
    end

    # A track kept on a device to play without a connection, until expires_at.
    # The app has to come online before then to renew it.
    create_table :offline_licenses, primary_key: %i[user_id device_id track_id] do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.string :device_id, null: false
      t.references :track, null: false, foreign_key: true
      t.datetime :expires_at, null: false
      t.timestamps
      t.index %i[user_id device_id expires_at]
    end

    create_table :playlists do |t|
      t.references :user, null: false, foreign_key: true
      t.string :name, null: false
      t.boolean :collaborative, null: false, default: false
      t.boolean :public, null: false, default: false
      # Goes up with every change: the app compares it to know what it has is current.
      t.bigint :version, null: false, default: 1
      t.integer :items_count, null: false, default: 0
      t.timestamps
      t.check_constraint "char_length(name) BETWEEN 1 AND 100", name: "playlists_name_length"
    end

    create_table :playlist_collaborators, primary_key: %i[playlist_id user_id] do |t|
      t.references :playlist, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :user, null: false, foreign_key: true
      t.timestamps
    end

    # Order is a sortable string, not 1, 2, 3: moving an item writes one row.
    create_table :playlist_items do |t|
      t.references :playlist, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :track, null: false, foreign_key: true
      t.string :rank, null: false, collation: "C"
      t.references :added_by, null: false, foreign_key: { to_table: :users }
      t.timestamps
      t.index %i[playlist_id rank id]
    end

    # Streams in the last 7 days, refreshed by the weekly job: search ranks by it.
    add_column :tracks, :popularity, :integer, null: false, default: 0
    add_index :tracks, :title, using: :gin, opclass: :gin_trgm_ops
    add_index :artists, :name, using: :gin, opclass: :gin_trgm_ops
  end
end
