class CreateYoutubeTables < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.string :name, null: false
      t.string :token_digest, null: false, index: { unique: true } # SHA-256, never the token
      t.timestamps
    end

    # A resumable upload: the client sends chunks at the offset the server has.
    create_table :uploads do |t|
      t.references :user, null: false, foreign_key: true
      t.string :filename, null: false
      t.bigint :size, null: false
      t.string :sha256, null: false # what the whole file must hash to
      t.bigint :offset, null: false, default: 0
      t.string :state, null: false, default: "uploading" # uploading, complete, failed, aborted, expired
      t.string :error
      t.string :title
      t.string :visibility, null: false, default: "private"
      t.timestamptz :expires_at, null: false
      t.timestamps
    end
    add_index :uploads, :expires_at, where: "state = 'uploading'"

    create_table :videos do |t|
      t.references :user, null: false, foreign_key: true
      t.references :upload, null: false, foreign_key: true, index: { unique: true } # one upload, one video
      t.string :title, null: false
      t.text :description, null: false, default: ""
      t.string :visibility, null: false, default: "private" # public, unlisted, private
      t.string :state, null: false, default: "processing" # processing, ready, failed, deleted
      t.string :error
      t.integer :duration_ms
      t.integer :width
      t.integer :height
      t.boolean :has_audio
      t.bigint :view_count, null: false, default: 0
      t.timestamptz :published_at
      t.timestamps
    end
    add_index :videos, %i[created_at id], where: "state = 'ready' AND visibility = 'public'", name: "index_videos_feed"
    add_index :videos, %i[user_id created_at id]

    create_table :renditions do |t|
      t.references :video, null: false, foreign_key: true
      t.string :kind, null: false, default: "video" # video, or the one audio track
      t.string :name, null: false # 240p, or audio
      t.integer :width, null: false
      t.integer :height, null: false
      t.string :codecs, null: false
      t.integer :bandwidth # peak bits per second, for the player's choice
      t.integer :average_bandwidth
      t.string :state, null: false, default: "pending" # pending, ready, failed
      t.timestamptz :ready_at
      t.timestamps
    end
    add_index :renditions, %i[video_id name], unique: true

    create_table :segments do |t|
      t.references :rendition, null: false, foreign_key: true, index: false
      t.integer :index, null: false
      t.integer :start_ms, null: false
      t.integer :duration_ms, null: false
      t.integer :bytes, null: false
    end
    add_index :segments, %i[rendition_id index], unique: true

    # The processing of a video is a graph of tasks. A task becomes ready when the
    # tasks it depends on are done; workers take ready tasks with SKIP LOCKED.
    create_table :tasks do |t|
      t.references :video, null: false, foreign_key: true
      t.string :kind, null: false # probe, transcode, thumbnail, package, publish, purge
      t.string :rendition # for transcode and package
      t.jsonb :args, null: false, default: {}
      t.string :state, null: false # waiting, ready, running, done, failed, cancelled
      t.integer :pending_deps, null: false, default: 0
      t.integer :priority, null: false, default: 0 # lower runs first
      t.integer :attempts, null: false, default: 0
      t.integer :max_attempts, null: false, default: 3
      t.timestamptz :run_after, null: false, default: -> { "now()" }
      t.string :lease_owner # changes with every claim: the fencing token
      t.timestamptz :lease_until
      t.string :last_error
      t.timestamptz :finished_at
      t.timestamps
    end
    add_index :tasks, %i[priority id], where: "state = 'ready'", name: "index_tasks_ready"
    add_index :tasks, :lease_until, where: "state = 'running'", name: "index_tasks_running"

    create_table :task_edges, id: false do |t|
      t.bigint :task_id, null: false # waits for
      t.bigint :depends_on_id, null: false
    end
    add_foreign_key :task_edges, :tasks, column: :task_id
    add_foreign_key :task_edges, :tasks, column: :depends_on_id
    add_index :task_edges, %i[task_id depends_on_id], unique: true
    add_index :task_edges, :depends_on_id

    # View counts move from Redis to Postgres in batches; a batch id applied once.
    create_table :view_flushes, id: false do |t|
      t.uuid :batch_id, null: false, primary_key: true
      t.bigint :video_id, null: false
      t.integer :views, null: false
      t.timestamptz :created_at, null: false, default: -> { "now()" }
    end
  end
end
