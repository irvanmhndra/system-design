class CreateCrawlerTables < ActiveRecord::Migration[8.1]
  def change
    # One per website. next_fetch_at is what makes the crawler polite: only one
    # worker at a time gets a host, and not before this moment.
    create_table :hosts do |t|
      t.text :origin, null: false, index: { unique: true } # https://example.com
      t.datetime :next_fetch_at, null: false, index: true
      t.float :delay, null: false, default: 1.0 # seconds between two requests
      t.integer :failures, null: false, default: 0 # in a row
      t.integer :urls_count, null: false, default: 0
      t.text :robots
      t.datetime :robots_checked_at
      t.timestamps
    end

    # Every URL ever seen. Those with a due_at are the "frontier": still to be
    # fetched, for the first time or again.
    create_table :urls do |t|
      t.references :host, null: false, foreign_key: true, index: false
      t.text :url, null: false
      t.text :url_hash, null: false, index: { unique: true } # URLs can be too long for an index
      t.integer :depth, null: false # clicks from a seed
      t.text :status, null: false, default: "new"
      t.text :reason
      t.datetime :due_at # NULL: never (again)
      t.integer :attempts, null: false, default: 0 # failures in a row
      t.datetime :fetched_at
      t.integer :interval_seconds, null: false, default: 1.day.to_i # until the next visit
      t.text :etag
      t.text :last_modified
      t.timestamps
      t.index [ :host_id, :depth, :id ], where: "due_at IS NOT NULL", name: "index_urls_frontier"
      t.check_constraint "status IN ('new', 'fetched', 'redirected', 'skipped', 'gone', 'failed')", name: "urls_status"
    end

    create_table :pages, primary_key: :url_id do |t|
      t.text :title, null: false
      t.text :text, null: false
      t.text :text_hash, null: false, index: true
      t.bigint :simhash # NULL: too short to compare
      t.integer :bands, array: true, null: false, default: [] # the simhash in 4 pieces, see Simhash
      t.references :duplicate_of, foreign_key: { to_table: :pages, primary_key: :url_id, on_delete: :nullify }
      t.virtual :searchable, type: :tsvector, stored: true,
                             as: "setweight(to_tsvector('simple', title), 'A') || setweight(to_tsvector('simple', text), 'B')"
      t.timestamps
      t.index :bands, using: :gin
      t.index :searchable, using: :gin
    end
    add_foreign_key :pages, :urls

    create_table :links, primary_key: [ :from_id, :to_id ] do |t|
      t.bigint :from_id, null: false
      t.bigint :to_id, null: false, index: true
      t.foreign_key :urls, column: :from_id
      t.foreign_key :urls, column: :to_id
    end
  end
end
