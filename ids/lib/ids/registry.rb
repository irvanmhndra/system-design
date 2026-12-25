module Ids
  # Who may use which worker number. There are 1024, and two servers with the same
  # one make the same ids. A number in a config file works until somebody copies the
  # file, so it is borrowed here.
  #
  # The trick: a lease isn't "you may work until 10:00" but "you may write times up
  # to 10:00 into ids". The next one to get this number may only write later times.
  # So the ids of two holders can't be equal, whatever their clocks say, and also
  # when the first one was frozen, wakes up and goes on. Nobody has to notice
  # anything in time.
  class Registry
    TTL = 10_000 # milliseconds
    Lease = Data.define(:worker, :epoch, :after, :till)

    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS workers (
        id      integer PRIMARY KEY CHECK (id BETWEEN 0 AND 1023),
        holder  text,
        epoch   bigint NOT NULL DEFAULT 0,  -- how often it was given out
        till    bigint NOT NULL DEFAULT 0   -- ms; no id of a holder has a later time
      );
      CREATE TABLE IF NOT EXISTS blocks (
        name    text PRIMARY KEY,
        next    bigint NOT NULL
      );
    SQL
    NOW = "(extract(epoch FROM clock_timestamp()) * 1000)::bigint"

    def initialize(url, workers: Layout::WORKERS, ttl: TTL)
      @db, @ttl = PG.connect(url), ttl
      @db.exec("SET client_min_messages = warning; #{SCHEMA}")
      @db.exec_params("INSERT INTO workers (id) SELECT generate_series(0, $1::int - 1) ON CONFLICT DO NOTHING", [ workers ])
    end

    # A number that nobody has, the one that has been free for the longest time.
    # SKIP LOCKED: a hundred servers that start together don't queue for one row.
    def acquire(holder)
      row = query(<<~SQL, [ holder, @ttl ]).first
        WITH free AS (
          SELECT id, till FROM workers WHERE till < #{NOW} ORDER BY till, id LIMIT 1 FOR UPDATE SKIP LOCKED
        )
        UPDATE workers SET holder = $1, epoch = epoch + 1, till = #{NOW} + $2::bigint
        FROM free WHERE workers.id = free.id
        RETURNING workers.id, epoch, free.till AS after, workers.till
      SQL
      row && Lease.new(worker: row["id"].to_i, epoch: row["epoch"].to_i, after: row["after"].to_i, till: row["till"].to_i)
    end

    # Also when it has run out, as long as nobody else got it since: the epoch tells.
    # Returns nil when somebody did.
    def renew(lease)
      row = query(<<~SQL, [ lease.worker, lease.epoch, @ttl ]).first
        UPDATE workers SET till = greatest(till, #{NOW} + $3::bigint) WHERE id = $1 AND epoch = $2 RETURNING till
      SQL
      row && lease.with(till: row["till"].to_i)
    end

    # Free at once for the next one, who starts after the last id that was made.
    def release(lease, last)
      query("UPDATE workers SET holder = NULL, till = $3 WHERE id = $1 AND epoch = $2", [ lease.worker, lease.epoch, [ last, lease.after ].max ])
    end

    def close = @db.close

    private

    # After an error the connection may be dead. The next question gets a new one.
    def query(...)
      @db.reset unless @db.status == PG::CONNECTION_OK
      @db.exec_params(...)
    end
  end
end
