module Logs
  # Query logs. Always bounded by time (default: the last hour), so Postgres
  # only scans the partitions in range ("partition pruning"), then narrows
  # with the (service, ts) index, the trace index, or the full-text GIN index.
  module Search
    Err = ApplicationController::ApiError
    MAX_RANGE = 7.days

    module_function

    # Keyset pagination on (ts, id) DESC: fast at any depth, stable while new
    # logs keep arriving (OFFSET would shift under you).
    def call(service: nil, level: nil, q: nil, trace_id: nil, since: nil, until_time: nil, cursor: nil, limit: 100)
      until_time ||= Time.current
      since ||= until_time - 1.hour
      raise Err.new("range_too_large", "since..until can span at most 7 days", :unprocessable_content) if until_time - since > MAX_RANGE

      scope = LogEntry.where(ts: since..until_time)
      scope = scope.where(service:) if service.present?
      scope = scope.where(level: levels_from(level)) if level.present?
      scope = scope.where(trace_id:) if trace_id.present?
      scope = scope.where("search @@ websearch_to_tsquery('simple', ?)", q) if q.present?
      if cursor
        ts, id = decode(cursor)
        scope = scope.where("(ts, id) < (?, ?)", ts, id)
      end

      rows = scope.order(ts: :desc, id: :desc).limit(limit + 1).to_a
      page = rows.first(limit)
      { logs: page, next_cursor: rows.size > limit ? encode(page.last) : nil, since: since.iso8601, until: until_time.iso8601 }
    end

    # level=warn means "warn and worse" — what you want when debugging.
    def levels_from(level)
      i = LogEntry::LEVELS.index(level) or raise Err.new("invalid_level", "level must be one of #{LogEntry::LEVELS.join(", ")}", :unprocessable_content)
      LogEntry::LEVELS[i..]
    end

    def encode(entry) = Base64.urlsafe_encode64("#{entry.ts.utc.iso8601(6)}|#{entry.id_value}", padding: false)

    def decode(cursor)
      ts, id = Base64.urlsafe_decode64(cursor).split("|", 2)
      [ Time.iso8601(ts), Integer(id) ]
    rescue ArgumentError
      raise Err.new("invalid_cursor", "cursor is malformed", :unprocessable_content)
    end
  end
end
