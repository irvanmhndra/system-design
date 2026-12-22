# Which seats are free, for thousands of people looking at the same time. One
# second old is fine: the map is a hint, HoldSeats is the truth.
module SeatMap
  FRESH_FOR = 1 # second
  BUILD_FOR = 5 # seconds one process gets to rebuild it

  # Returns JSON text, ready to send.
  def self.json(event)
    key = "seatmap:#{event.id}"
    Sidekiq.redis do |redis|
      fresh, old = redis.call("MGET", "#{key}:fresh", key)
      return old if fresh && old
      # It's stale. One caller rebuilds, the others take the old one. Otherwise
      # everyone rebuilds in the same moment, every second (a cache stampede).
      return old if old && !redis.call("SET", "#{key}:building", 1, "NX", "EX", BUILD_FOR)

      build(event).tap do |json|
        redis.call("SET", key, json, "EX", 60)
        redis.call("SET", "#{key}:fresh", 1, "EX", FRESH_FOR)
        redis.call("DEL", "#{key}:building")
      end
    end
  end

  # [[id, number, free?], ...] per row: a full venue in a few hundred KB.
  def self.build(event)
    free = Seat.free.where(event_id: event.id).pluck(:id).to_set
    rows = event.seats.order(:section, :row, :number).pluck(:section, :row, :number, :price_cents, :id)
    sections = rows.group_by(&:first).map do |name, seats|
      { name:, price_cents: seats.map { |seat| seat[3] }.min, free: seats.count { |seat| free.include?(seat[4]) },
        rows: seats.group_by { |seat| seat[1] }.map { |row, list| { row:, seats: list.map { |seat| [ seat[4], seat[2], free.include?(seat[4]) ? 1 : 0 ] } } } }
    end
    { sections:, at: Time.current }.to_json
  end
  private_class_method :build
end
