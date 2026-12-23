# Counts again from the archive, compares with the counts of the stream, and
# corrects them. The stream is fast and nearly right; this is slow and right.
# (Two paths for the same numbers: the "lambda architecture".)
#
# They can differ because the stream remembers click ids for a limited time: a
# retry after that is counted twice. Or because the stream code had a bug.
class Reconcile
  class Busy < StandardError; end
  class ArchiveBehind < StandardError; end

  LOCK = 4_242_001

  def self.call(from_ms:, to_ms:, fix: false) = new(from_ms, to_ms).call(fix:)

  def initialize(from_ms, to_ms)
    @from = Pipeline.window_start(from_ms)
    @to = Pipeline.window_start(to_ms + Pipeline.settings.window_ms - 1)
  end

  def call(fix:)
    with_lock do
      counted, positions = snapshot
      differences = compare(counted, recount(positions))
      AdClick.add(differences.to_h { |key, delta| [ key, [ delta, 0 ] ] }) if fix
      record(differences, fix)
    end
  end

  private

  # The counts and the positions they belong to, at the same moment. They're
  # committed together, so a snapshot of both always fits: no need to stop the
  # aggregators while comparing.
  def snapshot
    ActiveRecord::Base.transaction(isolation: :repeatable_read) do
      [ AdClick.counts(@from, @to), Checkpoint.positions("aggregator") ]
    end
  end

  # Exactly the clicks that the snapshot has counted, no more and no less.
  def recount(positions)
    archived = Checkpoint.positions("archiver")
    behind = positions.select { |partition, position| Pipeline.after?(position, archived.fetch(partition, "0-0")) }
    raise ArchiveBehind, "partitions #{behind.keys.join(', ')} aren't archived that far yet" if behind.any?

    counts = Hash.new(0)
    seen = Set.new
    Archive.each_click(@from) do |partition, click|
      next if Pipeline.after?(click["sid"], positions.fetch(partition, "0-0"))
      next unless seen.add?(click["id"]) # the first copy counts

      start = Pipeline.window_start(click["at"])
      counts[[ click["ad"], start, click["c"] ]] += 1 if start >= @from && start < @to
    end
    counts
  end

  def compare(counted, recounted)
    (counted.keys | recounted.keys).sort.filter_map do |key|
      delta = recounted.fetch(key, 0) - counted.fetch(key, 0)
      [ key, delta ] unless delta.zero?
    end
  end

  # The fix adds the difference instead of setting the number: the aggregators
  # keep adding clicks that came after the snapshot, and both must count.
  def record(differences, fix)
    Reconciliation.create!(
      from_time: Pipeline.time(@from), to_time: Pipeline.time(@to), differences: differences.size,
      clicks_moved: differences.sum { |_, delta| delta.abs }, fixed: fix,
      details: differences.first(50).map { |(ad, start, country), delta| { ad_id: ad, window_start: Pipeline.time(start).iso8601(3), country:, delta: } }
    )
  end

  # Two at the same time would both add the same difference.
  def with_lock
    connection = ActiveRecord::Base.connection
    raise Busy, "another reconciliation is running" unless connection.select_value("SELECT pg_try_advisory_lock(#{LOCK})")

    begin
      yield
    ensure
      connection.select_value("SELECT pg_advisory_unlock(#{LOCK})")
    end
  end
end
