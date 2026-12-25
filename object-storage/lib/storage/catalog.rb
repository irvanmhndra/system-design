module Storage
  # What exists, in Postgres. An object is a name for a list of blobs; a blob is some
  # bytes that never change, cut into stripes; a stripe is 6 shards on 6 nodes.
  #
  # A blob is written down here before its first shard goes to a node. So there is never
  # a shard that nobody knows about, and cleaning up never has to search the nodes.
  #
  #   writing -> kept -> trash -> gone
  class Catalog
    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS blobs (
        id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        state      text NOT NULL DEFAULT 'writing' CHECK (state IN ('writing', 'kept', 'trash')),
        changed_at timestamptz NOT NULL DEFAULT now(),
        size       bigint NOT NULL DEFAULT 0,
        etag       text
      );
      CREATE INDEX IF NOT EXISTS blobs_unfinished ON blobs (state, changed_at) WHERE state <> 'kept';
      CREATE TABLE IF NOT EXISTS stripes (
        blob_id bigint NOT NULL REFERENCES blobs ON DELETE CASCADE,
        number  integer NOT NULL,
        size    integer NOT NULL,
        ids     text[] NOT NULL,   -- one for each shard
        nodes   text[] NOT NULL,   -- where each shard is
        PRIMARY KEY (blob_id, number)
      );
      CREATE TABLE IF NOT EXISTS objects (
        bucket     text NOT NULL,
        key        text COLLATE "C" NOT NULL,
        size       bigint NOT NULL,
        etag       text NOT NULL,
        type       text NOT NULL,
        blobs      bigint[] NOT NULL,
        created_at timestamptz NOT NULL DEFAULT now(),
        PRIMARY KEY (bucket, key)
      );
      CREATE TABLE IF NOT EXISTS uploads (
        id text PRIMARY KEY, bucket text NOT NULL, key text NOT NULL, type text NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
      );
      CREATE TABLE IF NOT EXISTS parts (
        upload_id text NOT NULL REFERENCES uploads ON DELETE CASCADE,
        number    integer NOT NULL CHECK (number BETWEEN 1 AND 10000),
        blob_id   bigint NOT NULL REFERENCES blobs,
        PRIMARY KEY (upload_id, number)
      );
    SQL
    PORTION = 500
    Stripe = Data.define(:blob, :number, :size, :ids, :nodes)
    Found = Data.define(:bucket, :key, :size, :etag, :type, :blobs, :created_at)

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

    def start_blob = ask("INSERT INTO blobs DEFAULT VALUES RETURNING id")[0][0].to_i

    def add_stripe(blob, number, size, ids, nodes)
      ask("INSERT INTO stripes VALUES ($1, $2, $3, $4, $5)", blob, number, size, list(ids.map { it.unpack1("H*") }), list(nodes))
      ask("UPDATE blobs SET changed_at = now() WHERE id = $1", blob)
    end

    def move_shard(stripe, index, id, node)
      ask(<<~SQL, stripe.blob, stripe.number, index + 1, id.unpack1("H*"), node, stripe.ids[index].unpack1("H*")).any?
        UPDATE stripes SET ids[$3] = $4, nodes[$3] = $5
        WHERE blob_id = $1 AND number = $2 AND ids[$3] = $6 AND EXISTS (SELECT 1 FROM blobs WHERE id = $1 AND state <> 'trash' FOR SHARE)
        RETURNING 1
      SQL
    end

    # The moment an object exists: one transaction. Before it, readers get the old one,
    # after it the new one, and never a mix.
    def publish(bucket, key, blob, size, etag, type)
      with do |db|
        db.transaction do
          keep(db, blob, size, etag)
          put_object(db, bucket, key, [ blob ], size, etag, type)
        end
      end
    end

    def find(bucket, key)
      row = ask("SELECT size, etag, type, blobs, created_at FROM objects WHERE bucket = $1 AND key = $2", bucket, key)[0]
      row && Found.new(bucket:, key:, size: row[0].to_i, etag: row[1], type: row[2], blobs: PG::TextDecoder::Array.new.decode(row[3]).map(&:to_i), created_at: row[4])
    end

    def stripes(blobs)
      ask("SELECT blob_id, number, size, ids, nodes FROM stripes WHERE blob_id = ANY($1::bigint[]) ORDER BY array_position($1::bigint[], blob_id), number", list(blobs)).map { stripe(it) }
    end

    def remove(bucket, key)
      with do |db|
        db.transaction do
          old = db.exec_params("DELETE FROM objects WHERE bucket = $1 AND key = $2 RETURNING blobs", [ bucket, key ]).values[0]
          throw_away(db, old[0]) if old
        end
      end
    end

    # Keys in order. With a delimiter, everything below one "folder" is a single entry,
    # and we jump over what is in it: a folder with a million files costs one step.
    def list_keys(bucket, prefix: "", delimiter: nil, after: "", limit: 1000)
      found, folders = [], []
      from, inclusive = after, false
      while found.size + folders.size < limit
        rows = ask(<<~SQL, bucket, prefix, from, limit - found.size - folders.size)
          SELECT key, size, etag, created_at FROM objects
          WHERE bucket = $1 AND key >= $2 AND starts_with(key, $2) AND key #{inclusive ? ">=" : ">"} $3 ORDER BY key LIMIT $4
        SQL
        jump = nil
        rows.each do |key, size, etag, created_at|
          cut = delimiter && key.index(delimiter, prefix.length)
          if cut
            folder = key[0...cut + delimiter.length]
            folders << folder unless folder <= after
            jump = folder[0...-1] + (folder[-1].ord + 1).chr(Encoding::UTF_8) # the first key behind it
            break
          end
          found << { key:, size: size.to_i, etag:, created_at: }
        end
        break unless jump

        from, inclusive = jump, true
      end
      last = [ found.last&.fetch(:key), folders.last ].compact.max
      { objects: found, folders:, after: (last if found.size + folders.size == limit) }
    end

    def start_upload(bucket, key, type)
      SecureRandom.hex(16).tap { ask("INSERT INTO uploads (id, bucket, key, type) VALUES ($1, $2, $3, $4)", it, bucket, key, type) }
    end

    def upload(id) = ask("SELECT bucket, key, type FROM uploads WHERE id = $1", id)[0] || raise(NotFound, "no such upload")

    # A part that is sent again replaces the first one.
    def add_part(upload, number, blob, size, etag)
      with do |db|
        db.transaction do
          db.exec_params("SELECT 1 FROM uploads WHERE id = $1 FOR UPDATE", [ upload ]).ntuples == 1 || raise(NotFound, "no such upload")
          old = db.exec_params("SELECT blob_id FROM parts WHERE upload_id = $1 AND number = $2", [ upload, number ]).values[0]
          db.exec_params("INSERT INTO parts VALUES ($1, $2, $3) ON CONFLICT (upload_id, number) DO UPDATE SET blob_id = excluded.blob_id", [ upload, number, blob ])
          keep(db, blob, size, etag)
          throw_away(db, "{#{old[0]}}") if old
        end
      end
    end

    # wanted: [[number, etag]] as the client remembers them. Its list counts, not ours.
    def complete(upload, wanted)
      with do |db|
        db.transaction do
          bucket, key, type = db.exec_params("SELECT bucket, key, type FROM uploads WHERE id = $1 FOR UPDATE", [ upload ]).values[0] || raise(NotFound, "no such upload")
          have = db.exec_params("SELECT number, blob_id, size, etag FROM parts JOIN blobs ON blobs.id = blob_id WHERE upload_id = $1", [ upload ]).values.to_h { |number, *rest| [ number.to_i, rest ] }
          raise Invalid, "parts must be in order" unless wanted.any? && wanted.map(&:first).each_cons(2).all? { |a, b| a < b }

          chosen = wanted.map { |number, etag| have[number].then { it && it[2] == etag ? it : raise(Invalid, "part #{number} isn't here, or is another one") } }
          etag = "#{Digest::MD5.hexdigest(chosen.map { [ it[2] ].pack("H*") }.join)}-#{chosen.size}"
          put_object(db, bucket, key, chosen.map { it[0].to_i }, chosen.sum { it[1].to_i }, etag, type)
          throw_away(db, list(have.except(*wanted.map(&:first)).values.map(&:first)))
          db.exec_params("DELETE FROM uploads WHERE id = $1", [ upload ])
          etag
        end
      end
    end

    def abort(upload)
      with do |db|
        db.transaction do
          db.exec_params("SELECT 1 FROM uploads WHERE id = $1 FOR UPDATE", [ upload ])
          throw_away(db, list(db.exec_params("SELECT blob_id FROM parts WHERE upload_id = $1", [ upload ]).column_values(0)))
          db.exec_params("DELETE FROM uploads WHERE id = $1", [ upload ])
        end
      end
    end

    def give_up(blob) = ask("UPDATE blobs SET state = 'trash', changed_at = now() WHERE id = $1 AND state = 'writing'", blob)

    # What was begun long ago and never finished: the client is gone.
    def expire(writing:, uploads:)
      ask("SELECT id FROM uploads WHERE created_at < now() - $1 * interval '1 second'", uploads).each { |id,| abort(id) }
      ask("UPDATE blobs SET state = 'trash', changed_at = now() WHERE state = 'writing' AND changed_at < now() - $1 * interval '1 second'", writing)
    end

    # Goes on behind the last one, also when that one couldn't be deleted. Otherwise a
    # few that have to wait for a dead node would block everything behind them.
    def each_trash(older_than:)
      after = 0
      loop do
        ids = ask("SELECT id FROM blobs WHERE state = 'trash' AND changed_at < now() - $1 * interval '1 second' AND id > $2 ORDER BY id LIMIT $3", older_than, after, PORTION).map { it[0].to_i }
        ids.each { yield it }
        return if ids.size < PORTION

        after = ids.last
      end
    end

    def forget(blob) = ask("DELETE FROM blobs WHERE id = $1 AND state = 'trash'", blob)

    def each_stripe
      after = [ 0, -1 ]
      loop do
        rows = ask("SELECT s.blob_id, s.number, s.size, s.ids, s.nodes FROM stripes s JOIN blobs b ON b.id = s.blob_id WHERE b.state = 'kept' AND (s.blob_id, s.number) > ($1, $2) ORDER BY s.blob_id, s.number LIMIT $3", *after, PORTION)
        break if rows.empty?

        yield rows.map { stripe(it) }
        after = rows.last.first(2)
      end
    end

    private

    def put_object(db, bucket, key, blobs, size, etag, type)
      # Two at the same moment: the second waits here and then sees the first one's blobs.
      db.exec_params("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [ "#{bucket}/#{key}" ])
      old = db.exec_params("SELECT blobs FROM objects WHERE bucket = $1 AND key = $2", [ bucket, key ]).values[0]
      db.exec_params(<<~SQL, [ bucket, key, size, etag, type, list(blobs) ])
        INSERT INTO objects (bucket, key, size, etag, type, blobs) VALUES ($1, $2, $3, $4, $5, $6)
        ON CONFLICT (bucket, key) DO UPDATE SET size = excluded.size, etag = excluded.etag, type = excluded.type, blobs = excluded.blobs, created_at = now()
      SQL
      throw_away(db, old[0]) if old
    end

    # A blob that took so long that it was thrown away can't be used any more.
    def keep(db, blob, size, etag)
      kept = db.exec_params("UPDATE blobs SET state = 'kept', size = $2, etag = $3, changed_at = now() WHERE id = $1 AND state = 'writing'", [ blob, size, etag ]).cmd_tuples
      raise Unavailable, "the upload took too long" if kept.zero?
    end

    def throw_away(db, blobs) = db.exec_params("UPDATE blobs SET state = 'trash', changed_at = now() WHERE id = ANY($1::bigint[])", [ blobs ])

    def stripe(row)
      decode = PG::TextDecoder::Array.new
      Stripe.new(blob: row[0].to_i, number: row[1].to_i, size: row[2].to_i, ids: decode.decode(row[3]).map { [ it ].pack("H*") }, nodes: decode.decode(row[4]))
    end

    def list(values) = PG::TextEncoder::Array.new.encode(values)
    def ask(sql, *values) = with { |db| db.exec_params(sql, values).values }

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
