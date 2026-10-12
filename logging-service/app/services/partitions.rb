# Daily partitions of log_entries: create upcoming days ahead of time, drop
# days older than the retention period. Run daily (and at boot in dev/test).
module Partitions
  AHEAD = 3 # days created in advance, so a late job never makes inserts fail

  module_function

  def maintain!(today: Date.current, retention_days: Rails.configuration.x.retention_days)
    (today - 1..today + AHEAD).each { create_for(it) } # yesterday too: clients may send slightly old logs
    existing.each { |day| drop_for(day) if day < today - retention_days }
  end

  def create_for(day)
    conn.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS #{name(day)} PARTITION OF log_entries
      FOR VALUES FROM ('#{day.iso8601}') TO ('#{(day + 1).iso8601}')
    SQL
  end

  # Retention = DROP TABLE: instant, frees disk at once, no vacuum needed.
  def drop_for(day) = conn.execute("DROP TABLE IF EXISTS #{name(day)}")

  def existing
    conn.select_values(<<~SQL).map { Date.strptime(it.delete_prefix("log_entries_"), "%Y%m%d") }
      SELECT c.relname FROM pg_inherits i
      JOIN pg_class c ON c.oid = i.inhrelid JOIN pg_class p ON p.oid = i.inhparent
      WHERE p.relname = 'log_entries'
    SQL
  end

  # Oldest/newest timestamp we can store right now (what partitions exist).
  def window
    days = existing
    days.empty? ? nil : (days.min.beginning_of_day...(days.max + 1).beginning_of_day)
  end

  # The ingest path checks every entry against the window; asking Postgres
  # each time would cost a query per request, and partitions change daily.
  def cached_window = Rails.cache.fetch("partitions:window", expires_in: 1.minute) { window }

  def name(day) = "log_entries_#{day.strftime("%Y%m%d")}"
  def conn = ActiveRecord::Base.connection
end
