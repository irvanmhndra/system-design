# Takes the plays an app reports for one listener: a batch, often sent late
# (offline listening) and sometimes twice (no answer came back, so the app
# sends the same batch again).
#
# Each play carries the app's own id. The unique index on (user_id, event_id)
# makes a repeat a no-op, whichever request or thread it comes in, so the app
# may retry as often as it likes.
class PlayIngest
  MAX_BATCH = 500
  # The app has to come online at least this often to keep playing offline;
  # anything older can't be a real offline play.
  MAX_AGE = OfflineLicense::VALID_FOR
  CLOCK_SKEW = 5.minutes
  REASONS = %w[finished skipped stopped].freeze
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  Result = Data.define(:accepted, :duplicates, :rejected)

  def self.call(user, items, now: Time.current) = new(user, now).call(items)

  def initialize(user, now)
    @user = user
    @now = now
  end

  def call(items)
    unless items.is_a?(Array) && items.size.between?(1, MAX_BATCH)
      raise AppError.new("invalid", "plays must be a list of 1 to #{MAX_BATCH}", :unprocessable_entity)
    end

    durations = Track.where(id: items.filter_map { |item| item["track_id"] if item.is_a?(Hash) && item["track_id"].is_a?(Integer) })
                     .pluck(:id, :duration_ms).to_h
    rows = []
    rejected = []
    items.each_with_index do |item, index|
      row, problem = parse(item, durations)
      problem ? rejected << { index:, code: problem } : rows << row
    end

    # Two plays with the same id in one batch: the first one wins, as it would
    # across two batches.
    rows = rows.uniq { |row| row[:event_id] }
    inserted = rows.empty? ? 0 : Play.insert_all(rows, unique_by: %i[user_id event_id], returning: [ :id ]).length
    Result.new(accepted: inserted, duplicates: items.size - rejected.size - inserted, rejected:)
  end

  private

  def parse(item, durations)
    return [ nil, "invalid" ] unless item.is_a?(Hash)

    id = item["id"]
    return [ nil, "invalid_id" ] unless id.is_a?(String) && id.match?(UUID)

    duration = durations[item["track_id"]] or return [ nil, "unknown_track" ]

    started_at = time(item["started_at"]) or return [ nil, "invalid_time" ]
    return [ nil, "in_the_future" ] if started_at > @now + CLOCK_SKEW
    return [ nil, "too_old" ] if started_at < @now - MAX_AGE

    ms = item["ms_played"]
    # A little over the length is fine (a buffer, a rounding app); a play
    # three times as long as its track is not a play.
    return [ nil, "invalid_ms_played" ] unless ms.is_a?(Integer) && ms.between?(0, duration + 10_000)

    reason = item["reason"]
    return [ nil, "invalid_reason" ] unless REASONS.include?(reason)

    [ { user_id: @user.id, event_id: id.downcase, track_id: item["track_id"], started_at:, ms_played: ms, reason: }, nil ]
  end

  def time(value)
    value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\dT/) ? Time.iso8601(value) : nil
  rescue ArgumentError
    nil
  end
end
