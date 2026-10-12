class CreateLoggingTables < ActiveRecord::Migration[8.1]
  def up
    # Who may send logs. Keys are stored hashed.
    create_table :services do |t|
      t.string :name, null: false
      t.string :api_key_digest, null: false
      t.integer :rate_limit_per_minute, null: false, default: 60_000 # log entries, not requests
      t.timestamps
    end
    add_index :services, :name, unique: true
    add_index :services, :api_key_digest, unique: true

    # Write-heavy, append-only, queried by time range, deleted by age:
    # a textbook case for RANGE partitioning by day. Each day is its own table,
    # so "WHERE ts > now() - 1h" only touches today's partition, and retention
    # is DROP TABLE (instant) instead of DELETE (slow, bloats the table).
    execute <<~SQL
      CREATE TABLE log_entries (
        id          bigint GENERATED ALWAYS AS IDENTITY,
        event_id    uuid        NOT NULL,           -- set by the client WITH ts: a retry carries both, so it can't duplicate
        ts          timestamptz NOT NULL,           -- when it happened (client clock)
        received_at timestamptz NOT NULL,           -- when we got it (our clock)
        service     text        NOT NULL,
        level       text        NOT NULL CHECK (level IN ('debug', 'info', 'warn', 'error', 'fatal')),
        message     text        NOT NULL,
        trace_id    text,                           -- ties one request together across services
        host        text,
        attrs       jsonb       NOT NULL DEFAULT '{}',          -- "attributes" in the API (the name clashes with ActiveRecord)
        search      tsvector GENERATED ALWAYS AS (to_tsvector('simple', message)) STORED,
        PRIMARY KEY (ts, id),                       -- a partitioned table's keys must include the partition key
        UNIQUE (event_id, ts)                       -- must include ts too (partition key)
      ) PARTITION BY RANGE (ts);

      -- Indexes on the parent are created on every partition automatically.
      CREATE INDEX log_entries_service_ts ON log_entries (service, ts DESC);
      CREATE INDEX log_entries_trace ON log_entries (trace_id) WHERE trace_id IS NOT NULL;
      CREATE INDEX log_entries_search ON log_entries USING gin (search);
      CREATE INDEX log_entries_errors ON log_entries (ts DESC) WHERE level IN ('error', 'fatal');
    SQL
  end

  def down
    drop_table :log_entries
    drop_table :services
  end
end
