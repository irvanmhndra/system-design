class LogEntry < ApplicationRecord
  LEVELS = %w[debug info warn error fatal].freeze
  # Composite key (partitioned table). Careful: `id` returns [ts, id];
  # the id column itself is `id_value`.
  self.primary_key = %i[ts id]

  def as_json(*)
    { id: id_value.to_s, event_id:, ts: ts.iso8601(3), service:, level:, message:, trace_id:, host:, attributes: attrs }
  end
end
