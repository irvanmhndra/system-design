module Logs
  # Accept a batch of log entries from a service. Does as little as possible
  # on the request path: validate, then append to the buffer. Storing and
  # indexing happen later in FlushLogsJob, so a slow database never slows the
  # services that are logging.
  module Ingest
    Err = ApplicationController::ApiError
    MAX_BATCH = 1_000
    MAX_MESSAGE = 8_000 # chars; longer messages are truncated, not rejected
    MAX_ATTRIBUTES_BYTES = 8_000
    MAX_CLOCK_SKEW = 1.hour
    UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    Result = Data.define(:accepted, :rejected)

    module_function

    def call(service:, entries:, now: Time.current)
      raise Err.new("batch_too_large", "at most #{MAX_BATCH} entries per request", :content_too_large) if entries.size > MAX_BATCH
      # Backpressure: if the flushers can't keep up, say so instead of eating
      # all of Redis' memory. Clients keep the batch and retry later.
      raise Err.new("buffer_full", "ingest is overloaded; retry later", :service_unavailable) if LogBuffer.full?
      unless RateLimit.allow?("ingest:#{service.name}", cost: entries.size, limit: service.rate_limit_per_minute)
        raise Err.new("rate_limited", "over #{service.rate_limit_per_minute} entries/minute", :too_many_requests)
      end

      window = Partitions.cached_window
      accepted = []
      rejected = []
      entries.each_with_index do |raw, index|
        entry, reason = normalize(raw, service.name, now, window)
        reason ? rejected << { index:, reason: } : accepted << entry
      end
      LogBuffer.push(accepted) if accepted.any?
      Result.new(accepted: accepted.size, rejected:)
    end

    # Returns [entry, nil] or [nil, reason]. One bad entry never fails the batch.
    def normalize(raw, service, now, window)
      return [ nil, "not_an_object" ] unless raw.is_a?(Hash)

      raw = storable(raw)

      level = raw["level"].to_s.downcase
      return [ nil, "invalid_level" ] unless LogEntry::LEVELS.include?(level)
      return [ nil, "missing_message" ] if raw["message"].blank?

      # De-duplication key is (event_id, ts): on a partitioned table every
      # unique key must include the partition key. So clients should set BOTH
      # when the event happens; a retry then carries identical values. Without
      # them we fill in defaults, and a retry would be stored twice.
      event_id = raw["event_id"].presence || SecureRandom.uuid
      return [ nil, "invalid_event_id" ] unless event_id.to_s.match?(UUID)

      ts = raw["ts"].present? ? (Time.iso8601(raw["ts"].to_s) rescue nil) : now
      return [ nil, "invalid_timestamp" ] unless ts
      return [ nil, "clock_skew" ] if ts > now + MAX_CLOCK_SKEW
      return [ nil, "outside_retention" ] unless window&.cover?(ts)

      attributes = raw["attributes"] || {}
      return [ nil, "invalid_attributes" ] unless attributes.is_a?(Hash)
      return [ nil, "attributes_too_large" ] if attributes.to_json.bytesize > MAX_ATTRIBUTES_BYTES

      [ { event_id:, ts: ts.utc.iso8601(6), received_at: now.utc.iso8601(6), service:, level:,
          message: raw["message"].to_s[0, MAX_MESSAGE], trace_id: raw["trace_id"].presence&.to_s&.[](0, 64),
          host: raw["host"].presence&.to_s&.[](0, 255), attrs: attributes }, nil ]
    end

    # Postgres can't store NUL in text, and rejects bytes that aren't UTF-8. Such an entry
    # would fail the INSERT of its whole batch, and again on every retry (a "poison
    # message"), so it's cleaned before it enters the buffer.
    def storable(value)
      case value
      when String then value.scrub("\uFFFD").delete("\u0000")
      when Hash then value.to_h { |k, v| [ storable(k.to_s), storable(v) ] }
      when Array then value.map { storable(it) }
      else value
      end
    end
  end
end
