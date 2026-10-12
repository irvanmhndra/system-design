# Drains the buffer into Postgres in batches of 1,000 (one multi-row INSERT
# each: far cheaper than 1,000 single inserts). Runs every few seconds; several
# can run at once, because the consumer group gives each one different entries.
class FlushLogsJob < ApplicationJob
  COLUMNS = %w[event_id ts received_at service level message trace_id host attrs].freeze

  def perform(consumer: "#{Socket.gethostname}-#{Process.pid}")
    window = Partitions.window
    LogBuffer.consume(consumer:) do |batch|
      rows = batch.map { |_id, entry| entry.slice(*COLUMNS) }
      # A partition may have been dropped (retention) since ingest. Those rows
      # have nowhere to go; skip them instead of failing the batch forever.
      rows.select! { window&.cover?(Time.iso8601(it["ts"])) }
      # Retries re-deliver entries: ON CONFLICT DO NOTHING on (event_id, ts).
      LogEntry.insert_all(rows) if rows.any?
    end
  end
end
