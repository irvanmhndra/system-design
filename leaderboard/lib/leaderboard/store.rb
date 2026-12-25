module Leaderboard
  # The truth. Postgres knows every result and the sum of each player on each board.
  # Everything in Redis can be made again from here.
  class Store
    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS results (
        match_id   text NOT NULL,
        player_id  text NOT NULL,
        points     integer NOT NULL CHECK (points BETWEEN 1 AND 10000),
        created_at timestamptz NOT NULL,
        PRIMARY KEY (match_id, player_id)       -- sent twice, counted once
      );
      CREATE TABLE IF NOT EXISTS totals (
        board      text NOT NULL,
        player_id  text NOT NULL,
        points     integer NOT NULL CHECK (points <= #{Value::MOST}),
        reached_at timestamptz NOT NULL,
        PRIMARY KEY (board, player_id)
      );
      CREATE INDEX IF NOT EXISTS totals_recent ON totals (reached_at);
    SQL
    TEXT = PG::TextDecoder::TimestampWithTimeZone.new

    def self.prepare(url)
      db = PG.connect(url)
      db.exec("SET client_min_messages = warning; #{SCHEMA}")
    ensure
      db&.close
    end

    def initialize(url)
      @url = url
      @free = Queue.new
    end

    # Returns the new sums { board => [points, reached_at] }, and whether this result was
    # new. Also the sums when it wasn't: the first time may have died before Redis heard
    # of it.
    def record(match_id, player_id, points, at)
      with do |db|
        db.transaction do
          added = db.exec_params(<<~SQL, [ match_id, player_id, points, at ]).cmd_tuples == 1
            INSERT INTO results (match_id, player_id, points, created_at) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING
          SQL
          [ added ? add(db, player_id, points, at) : sums(db, match_id, player_id), added ]
        end
      end
    rescue PG::CheckViolation
      raise Invalid, "too many points"
    end

    # Everything on these boards, in portions: a million rows don't fit into memory twice.
    def each_total(boards, since: nil, size: 5000)
      with do |db|
        after = [ "", "" ]
        loop do
          rows = db.exec_params(<<~SQL, [ PG::TextEncoder::Array.new.encode(boards), *after, size, since ]).values
            SELECT board, player_id, points, reached_at FROM totals
            WHERE board = ANY($1::text[]) AND (board, player_id) > ($2, $3) AND ($5::timestamptz IS NULL OR reached_at >= $5)
            ORDER BY board, player_id LIMIT $4
          SQL
          break if rows.empty?

          yield rows.map { |board, player, points, at| [ board, player, Value.pack(points.to_i, TEXT.decode(at)) ] }
          after = rows.last.first(2)
        end
      end
    end

    # Only one rebuild at a time. Returns false if somebody else is at it.
    def alone
      with do |db|
        return false if db.exec("SELECT pg_try_advisory_lock(8340)").getvalue(0, 0) == "f"

        begin
          yield
        ensure
          db.exec("SELECT pg_advisory_unlock(8340)")
        end
        true
      end
    end

    private

    # Boards in the same order for everybody, so two matches of one player don't lock
    # each other out.
    def add(db, player_id, points, at)
      to_sums(Periods.boards(at).values.sort.map do |board|
        db.exec_params(<<~SQL, [ board, player_id, points, at ]).values[0]
          INSERT INTO totals AS t (board, player_id, points, reached_at) VALUES ($1, $2, $3, $4)
          ON CONFLICT (board, player_id) DO UPDATE SET points = t.points + excluded.points, reached_at = greatest(t.reached_at, excluded.reached_at)
          RETURNING board, points, reached_at
        SQL
      end)
    end

    def sums(db, match_id, player_id)
      at = TEXT.decode(db.exec_params("SELECT created_at FROM results WHERE match_id = $1 AND player_id = $2", [ match_id, player_id ]).getvalue(0, 0))
      boards = PG::TextEncoder::Array.new.encode(Periods.boards(at).values)
      to_sums(db.exec_params("SELECT board, points, reached_at FROM totals WHERE player_id = $1 AND board = ANY($2::text[])", [ player_id, boards ]).values)
    end

    def to_sums(rows) = rows.to_h { |board, points, at| [ board, [ points.to_i, TEXT.decode(at) ] ] }

    # A small pool. A connection that broke is thrown away.
    def with
      db = begin
        @free.pop(true)
      rescue ThreadError
        PG.connect(@url)
      end
      yield db
    ensure
      if db
        healthy = db.status == PG::CONNECTION_OK && db.transaction_status == PG::PQTRANS_IDLE
        healthy ? @free << db : db.close
      end
    end
  end
end
