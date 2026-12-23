# Counts what people search for. A count goes to Redis first (one popular phrase
# would otherwise be one row that everybody waits for), and every second the
# pipeline moves the counts to Postgres.
#
# Nothing is lost or counted twice on the way: a batch is renamed first, so that
# new counts start a new hash, and its id is stored in the transaction that adds
# it. A crash at any point leaves a batch that is tried again, and adding it a
# second time does nothing.
module SearchLog
  # One person counts once an hour for a phrase. Otherwise a script that searches
  # for the same thing all day decides what everybody is suggested.
  #
  # Next to the searches ("s:" + phrase) it counts the people who are new to the
  # phrase ("p:" + phrase): one person with the same address every day is many
  # searches, but still one person. See MIN_COUNT.
  RECORD = RedisScript.new(<<~LUA)
    if redis.call('SET', KEYS[1], '1', 'NX', 'EX', ARGV[1]) then
      redis.call('HINCRBY', KEYS[2], 's:' .. ARGV[2], 1)
      if redis.call('SET', KEYS[4], '1', 'NX', 'EX', ARGV[4]) then
        redis.call('HINCRBY', KEYS[2], 'p:' .. ARGV[2], 1)
      end
      redis.call('SADD', KEYS[3], ARGV[3])
      return 1
    end
    return 0
  LUA

  CLAIM = RedisScript.new(<<~LUA)
    redis.call('SREM', KEYS[3], ARGV[1])
    if redis.call('EXISTS', KEYS[1]) == 0 then return 0 end
    redis.call('RENAME', KEYS[1], KEYS[2])
    redis.call('SADD', KEYS[4], ARGV[2])
    return 1
  LUA

  SLICE = 5000

  module_function

  def key(*parts) = Typeahead.key("searches", *parts)

  # Who searched for what is only kept as a digest: this isn't a history.
  def record(session_id, phrase)
    hour = Time.now.to_i / 3600
    seen = Digest::SHA256.hexdigest("#{session_id}\0#{phrase}")[0, 32]
    RECORD.call([ key("seen", seen), key("pending", hour), key("hours"), key("person", seen) ],
                [ Typeahead.settings.dedup_seconds, phrase, hour, (Typeahead.settings.keep_days + 1) * 86_400 ]) == 1
  end

  # Moves the counts to Postgres. Several pipelines may do this at once.
  def flush
    redis = Typeahead.redis
    redis.call("SMEMBERS", key("batches")).each { |name| apply(name) } # left by a crash
    redis.call("SMEMBERS", key("hours")).each do |hour|
      name = "#{hour}:#{SecureRandom.uuid}"
      apply(name) if CLAIM.call([ key("pending", hour), key("batch", name), key("hours"), key("batches") ], [ hour, name ]) == 1
    end
  end

  def apply(name)
    redis = Typeahead.redis
    hour, batch_id = name.split(":")
    fields = redis.call("HGETALL", key("batch", name)).to_h
    counts = fields.filter_map { |field, count| [ field[2..], count, fields.fetch("p:#{field[2..]}", 0) ] if field.start_with?("s:") }
    add(batch_id, Time.at(hour.to_i * 3600).utc, counts) if counts.any?
    redis.call("DEL", key("batch", name))
    redis.call("SREM", key("batches"), name)
  end

  # counts: [[phrase, searches, people new to it], ...]
  def add(batch_id, hour, counts)
    Phrase.transaction do
      next if Phrase.connection.exec_update("INSERT INTO count_batches (batch_id) VALUES ($1) ON CONFLICT DO NOTHING", "batch", [ batch_id ]).zero?

      # Sorted, so that two batches lock the same phrases in the same order.
      counts.sort.each_slice(SLICE) do |slice|
        texts, searches, people = slice.transpose
        Phrase.connection.exec_update(<<~SQL, "count", [ array(texts), array(searches), array(people), hour ])
          WITH batch AS (SELECT * FROM unnest($1::text[], $2::bigint[], $3::bigint[]) AS b(text, count, people)),
               known AS (INSERT INTO phrases (text) SELECT text FROM batch ORDER BY text
                         ON CONFLICT (text) DO UPDATE SET text = EXCLUDED.text RETURNING id, text)
          INSERT INTO phrase_counts (phrase_id, hour, count, people)
          SELECT known.id, $4::timestamp, batch.count, batch.people FROM batch JOIN known USING (text)
          ON CONFLICT (phrase_id, hour) DO UPDATE SET count = phrase_counts.count + EXCLUDED.count, people = phrase_counts.people + EXCLUDED.people
        SQL
      end
    end
  end

  def array(values) = PG::TextEncoder::Array.new.encode(values)

  # What is too old to matter: counts, phrases nobody searches for, nodes that are gone.
  def prune
    connection = Phrase.connection
    connection.exec_update("DELETE FROM phrase_counts WHERE hour < now() - make_interval(days => $1)", "prune", [ Typeahead.settings.keep_days ])
    connection.exec_update("DELETE FROM phrases p WHERE created_at < now() - interval '1 hour' AND NOT EXISTS (SELECT FROM phrase_counts c WHERE c.phrase_id = p.id)")
    connection.exec_update("DELETE FROM count_batches WHERE created_at < now() - interval '1 day'")
    connection.exec_update("DELETE FROM nodes WHERE seen_at < now() - interval '1 day'")
  end
end
