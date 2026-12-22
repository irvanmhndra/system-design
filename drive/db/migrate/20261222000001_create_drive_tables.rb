class CreateDriveTables < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.text :handle, null: false, index: { unique: true }
      t.text :name, null: false
      t.bigint :used_bytes, null: false, default: 0
      t.bigint :quota_bytes, null: false, default: 15.gigabytes
      t.bigint :change_seq, null: false, default: 0 # the last number used in this user's journal
      t.timestamps
      t.check_constraint "used_bytes >= 0", name: "users_used_bytes_positive"
    end

    # Files and folders. The tree is parent_id; a user's root has none.
    create_table :nodes do |t|
      t.references :owner, null: false, foreign_key: { to_table: :users }, index: false
      t.bigint :parent_id
      t.text :kind, null: false
      t.text :name, null: false
      t.integer :version, null: false, default: 0      # content: the current file_versions.number
      t.bigint :size, null: false, default: 0
      t.integer :lock_version, null: false, default: 0 # metadata: name and place
      t.datetime :trashed_at
      t.timestamps
      t.check_constraint "kind IN ('folder', 'file')", name: "nodes_kind"
      t.check_constraint "char_length(name) BETWEEN 1 AND 255", name: "nodes_name_length"
      t.index [ :id, :owner_id ], unique: true # target of the foreign key below
      t.index [ :parent_id, :owner_id ]
      t.index :owner_id, unique: true, where: "parent_id IS NULL", name: "index_nodes_one_root"
      t.index "parent_id, lower(name)", unique: true, where: "trashed_at IS NULL", name: "index_nodes_unique_name"
      t.index [ :owner_id, :trashed_at ], where: "trashed_at IS NOT NULL", name: "index_nodes_trash"
    end
    # Both columns together: a node can only live in a folder of the same drive.
    add_foreign_key :nodes, :nodes, column: [ :parent_id, :owner_id ], primary_key: [ :id, :owner_id ], on_delete: :cascade

    # One row per distinct piece of content, whoever uploaded it.
    create_table :chunks, id: false do |t|
      t.text :sha256, primary_key: true
      t.integer :size, null: false
      t.datetime :touched_at, null: false # garbage collection leaves recently touched chunks alone
      t.datetime :condemned_at            # set = being deleted; treat it as not there
      t.datetime :created_at, null: false
      t.check_constraint "sha256 ~ '^[0-9a-f]{64}$'", name: "chunks_sha256"
      t.index :touched_at
    end

    # Who has proved they hold a chunk's bytes, by uploading them.
    create_table :user_chunks, primary_key: [ :user_id, :chunk_sha ] do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.text :chunk_sha, null: false, index: true
      t.foreign_key :chunks, column: :chunk_sha, primary_key: :sha256, on_delete: :cascade
    end

    create_table :file_versions do |t|
      t.references :node, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :number, null: false
      t.bigint :size, null: false
      t.references :author, null: false, foreign_key: { to_table: :users }
      t.datetime :created_at, null: false
      t.index [ :node_id, :number ], unique: true
    end

    # A version is an ordered list of chunks.
    create_table :version_chunks, primary_key: [ :file_version_id, :position ] do |t|
      t.references :file_version, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.text :chunk_sha, null: false, index: true
      t.foreign_key :chunks, column: :chunk_sha, primary_key: :sha256 # no cascade: a used chunk can't be deleted
    end

    create_table :shares do |t|
      t.references :node, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :user, null: false, foreign_key: true
      t.text :role, null: false
      t.timestamps
      t.index [ :node_id, :user_id ], unique: true
      t.check_constraint "role IN ('viewer', 'editor')", name: "shares_role"
    end

    # An upload in progress. manifest = [{sha256, size}, ...] in file order.
    create_table :uploads, id: :uuid do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.references :parent, foreign_key: { to_table: :nodes, on_delete: :cascade } # a new file goes here
      t.references :node, foreign_key: { on_delete: :cascade }                     # or: a new version of this file
      t.text :name
      t.integer :base_version
      t.text :on_conflict, null: false, default: "fail"
      t.jsonb :manifest, null: false
      t.text :status, null: false, default: "pending"
      t.references :file_version, foreign_key: { on_delete: :nullify } # the result
      t.text :idempotency_key
      t.text :request_fingerprint
      t.datetime :expires_at, null: false
      t.timestamps
      t.index [ :user_id, :idempotency_key ], unique: true, where: "idempotency_key IS NOT NULL", name: "index_uploads_idempotency"
      t.index :expires_at, where: "status = 'pending'", name: "index_uploads_pending"
      t.check_constraint "status IN ('pending', 'completed', 'expired')", name: "uploads_status"
      t.check_constraint "on_conflict IN ('fail', 'copy')", name: "uploads_on_conflict"
      t.check_constraint "num_nonnulls(parent_id, node_id) = 1", name: "uploads_one_target"
    end

    # The journal each device reads to stay in sync: numbered per user, no gaps.
    # node_id has no foreign key: "it's gone" must outlive the node.
    create_table :changes, primary_key: [ :user_id, :seq ] do |t|
      t.references :user, null: false, foreign_key: true, index: false
      t.bigint :seq, null: false
      t.bigint :node_id, null: false
      t.datetime :created_at, null: false
    end
  end
end
