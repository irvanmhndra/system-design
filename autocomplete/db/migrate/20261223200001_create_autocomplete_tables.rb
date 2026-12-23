class CreateAutocompleteTables < ActiveRecord::Migration[8.1]
  def change
    # What people searched for, normalized.
    create_table :phrases do |t|
      t.text :text, null: false, index: { unique: true }
      t.datetime :created_at, null: false, default: -> { "now()" }
    end

    # How often, per hour: old hours weigh less, and are dropped in the end.
    create_table :phrase_counts, primary_key: %i[phrase_id hour] do |t|
      t.references :phrase, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.datetime :hour, null: false
      t.bigint :count, null: false # searches
      t.bigint :people, null: false # of them, by somebody who hadn't searched for it before
      t.index :hour
    end

    # Batches of counts that were already added: adding one again does nothing.
    create_table :count_batches, id: false do |t|
      t.uuid :batch_id, null: false, primary_key: true
      t.datetime :created_at, null: false, default: -> { "now()" }, index: true
    end

    create_table :blocked_terms do |t|
      t.text :term, null: false, index: { unique: true }
      t.datetime :created_at, null: false, default: -> { "now()" }
    end

    # A finished set of tries, one file a shard. The id is the version.
    create_table :snapshots do |t|
      t.text :state, null: false, default: "building" # building, ready, rejected, failed, deleted
      t.text :error
      t.bigint :phrases
      t.jsonb :shards, null: false, default: [] # [{"from", "phrases", "bytes", "sha256"}]
      t.datetime :created_at, null: false, default: -> { "now()" }
      t.datetime :ready_at
      t.check_constraint "state IN ('building', 'ready', 'rejected', 'failed', 'deleted')", name: "snapshots_state"
    end

    # One row: which version answers searches, and which one is on its way.
    create_table :serving do |t|
      t.references :active, foreign_key: { to_table: :snapshots }
      t.references :previous, foreign_key: { to_table: :snapshots }
      t.references :target, foreign_key: { to_table: :snapshots }
      t.datetime :target_since
      t.boolean :pinned, null: false, default: false # after a rollback, new builds wait
      t.boolean :build_requested, null: false, default: false
      t.check_constraint "id = 1", name: "serving_one_row"
    end

    # The shard nodes that are up, and the versions each has in memory.
    create_table :nodes do |t|
      t.text :address, null: false, index: { unique: true }
      t.integer :shard, null: false
      t.bigint :versions, array: true, null: false, default: []
      t.text :error
      t.datetime :seen_at, null: false
    end
  end
end
