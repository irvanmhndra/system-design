# Turns the counts into a new version: one file of finished answers for each
# shard. Searches never wait for this; they use the version before until every
# node has the new one.
class SnapshotBuilder
  LOCK = 718_114 # one builder at a time, whoever runs it

  # A search from one half-life ago counts half: what is popular now beats what
  # was popular for years, and yesterday's news sinks by itself. MIN_COUNT is
  # there for privacy: what only one or two people typed (a name, an address, a
  # password in the wrong box) is never suggested to others. So it counts people,
  # not searches.
  SCORES = <<~SQL.freeze
    SELECT text, score FROM (
      SELECT p.text, SUM(c.count * power(0.5::float8, GREATEST(extract(epoch FROM now()::timestamp - c.hour)::float8, 0) / 3600 / $1::float8)) AS score
      FROM phrase_counts c JOIN phrases p ON p.id = c.phrase_id
      GROUP BY p.id
      HAVING SUM(c.people) >= $2
      ORDER BY score DESC, p.text
      LIMIT $3
    ) best
  SQL

  # Returns the snapshot, or nil when another builder is busy.
  def self.run
    Snapshot.connection_pool.with_connection do |connection|
      next unless connection.select_value("SELECT pg_try_advisory_lock(#{LOCK})")

      begin
        new.run
      ensure
        connection.execute("SELECT pg_advisory_unlock(#{LOCK})")
      end
    end
  end

  def run
    # We have the lock, so whoever left these is gone.
    Snapshot.where(state: "building").update_all(state: "failed", error: "the builder stopped")
    Serving.row.update_columns(build_requested: false)
    @snapshot = Snapshot.create!
    write(entries)
    propose
    prune
    @snapshot
  rescue StandardError => e
    @snapshot&.update!(state: "failed", error: "#{e.class}: #{e.message}"[0, 500])
    raise
  end

  private

  def settings = Typeahead.settings

  def entries
    blocklist = Blocklist.current
    rows = Snapshot.connection.exec_query(SCORES, "scores", [ settings.half_life_hours, settings.min_count, settings.max_phrases ]).rows
    rows.reject { |text, _| blocklist.blocked?(text) }.sort_by! { |text, _| text.b }
  end

  def write(entries)
    shards = Layout.split(entries, settings.shards).each_with_index.map do |part, shard|
      data = Trie.build(part, top: settings.top)
      Snapshot.write_file(@snapshot.id, shard, data)
      { from: part.first&.first, phrases: part.size, bytes: data.bytesize, sha256: Digest::SHA256.hexdigest(data) }
    end
    # Only now does anybody look at the files.
    @snapshot.update!(state: "ready", phrases: entries.size, shards:, ready_at: Time.current)
  end

  # When something upstream breaks, the counts are what goes missing. An old
  # version is better than an empty one.
  def propose
    active = Serving.row.active_id && Snapshot.find(Serving.row.active_id).phrases
    if @snapshot.phrases.zero?
      reject("there are no phrases")
    elsif active && @snapshot.phrases < active * settings.min_size_ratio
      reject("only #{@snapshot.phrases} phrases, the active version has #{active}")
    else
      Serving.propose(@snapshot.id)
    end
  end

  def reject(reason) = @snapshot.update!(state: "rejected", error: reason)

  # Old versions stay for a while, to go back to.
  def prune
    Serving.row.with_lock_and_return do |serving|
      ready = Snapshot.where(state: "ready").order(id: :desc).pluck(:id)
      ready.drop(settings.keep_snapshots).excluding(serving.versions).each { |id| delete(id, "deleted") }
      Snapshot.where(state: %w[failed rejected]).pluck(:id).each { |id| Snapshot.delete_files(id) }
    end
  end

  def delete(id, state)
    Snapshot.where(id:).update_all(state:)
    Snapshot.delete_files(id)
  end
end
