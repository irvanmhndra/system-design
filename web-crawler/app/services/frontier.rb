# What to fetch next, and what to add. The whole queue is in Postgres: a
# crawler runs for weeks and gets restarted, and must not start over.
module Frontier
  LEASE = 1.minute # much longer than one fetch (Http::TOTAL_TIMEOUT)
  MAX_DEPTH = 6
  MAX_PER_HOST = 1000

  # Pick the HOST first, then its best URL. Picking URLs directly gives you ten
  # from the same website, and ten workers hammering it.
  #
  # Moving next_fetch_at into the future is the lease: nobody else gets this
  # host until we're done, or until we're presumed dead.
  CLAIM = <<~SQL.squish
    UPDATE hosts SET next_fetch_at = :lease WHERE id = (
      SELECT id FROM hosts WHERE next_fetch_at <= :now
        AND EXISTS (SELECT 1 FROM urls WHERE urls.host_id = hosts.id AND urls.due_at <= :now)
      ORDER BY next_fetch_at LIMIT 1 FOR UPDATE SKIP LOCKED
    ) RETURNING *
  SQL

  # Returns [host, url] or nil when there's nothing to do right now.
  def self.claim
    now = Time.current
    host = Host.find_by_sql([ CLAIM, { now:, lease: now + LEASE } ]).first or return
    # Closest to a seed first: the pages people find first matter most.
    url = host.urls.where(due_at: ..now).order(:depth, :id).first
    [ host, url ] if url
  end

  # Adds URLs we haven't seen. Returns the ids of all of them, seen or not.
  #
  # Two workers often find the same links at the same moment. Both insert, the
  # unique index picks one. Sorted, because two inserts that take the same rows
  # in opposite order wait for each other forever (a deadlock).
  def self.add(urls, depth:)
    return [] if urls.empty? || depth > MAX_DEPTH

    now = Time.current
    by_origin = urls.uniq.group_by { |url| NormalizeUrl.origin(url) }
    Host.insert_all(by_origin.keys.sort.map { |origin| { origin:, next_fetch_at: now } }, unique_by: :origin)
    hosts = Host.where(origin: by_origin.keys).index_by(&:origin)

    rows = by_origin.flat_map do |origin, list|
      # One endless website mustn't fill the whole frontier.
      next [] if hosts[origin].urls_count >= MAX_PER_HOST

      list.map { |url| { host_id: hosts[origin].id, url:, url_hash: Url.digest(url), depth:, due_at: now } }
    end
    return [] if rows.empty?

    added = Url.insert_all(rows.sort_by { |row| row[:url_hash] }, unique_by: :url_hash, returning: :host_id).rows.flatten
    added.tally.sort.each { |id, count| Host.where(id:).update_all([ "urls_count = urls_count + ?", count ]) }
    Url.where(url_hash: rows.pluck(:url_hash)).ids
  end
end
