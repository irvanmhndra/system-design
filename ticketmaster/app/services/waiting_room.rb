# 500,000 people at 10:00:00, 20,000 seats. Without a line in front, they all
# hit the seat map and the database at once, and whoever has the fastest script
# wins. So only `event.shoppers` people at a time may pick seats.
#
# Three Redis keys per event:
# - line:    sorted set, user -> place in line
# - inside:  sorted set, user -> when their turn ends
# - entered: set, those inside who have shown up
module WaitingRoom
  SHOW_UP_WITHIN = 30        # seconds. Many who are called have closed the tab
  SHOP_FOR = 10.minutes.to_i # longer than Order::HOLD_FOR, so there's time to pick and pay

  # Join, look, and let the next people in, all in one step. There's no job that
  # opens the door: everybody who asks "is it my turn?" moves the line along.
  # Returns ["inside", until] or ["waiting", place].
  CHECK = RedisScript.new(<<~LUA)
    local line, inside, entered = KEYS[1], KEYS[2], KEYS[3]
    local user, now, open, capacity, ticket = ARGV[1], tonumber(ARGV[2]), ARGV[3] == "1", tonumber(ARGV[4]), ARGV[5]

    for _, gone in ipairs(redis.call("ZRANGEBYSCORE", inside, "-inf", now)) do
      redis.call("ZREM", inside, gone)
      redis.call("SREM", entered, gone)
    end

    if ticket ~= "" and not redis.call("ZSCORE", inside, user) then redis.call("ZADD", line, "NX", ticket, user) end

    if open then
      local room = capacity - redis.call("ZCARD", inside)
      if room > 0 then
        local called = redis.call("ZPOPMIN", line, room)
        for i = 1, #called, 2 do redis.call("ZADD", inside, now + ARGV[6], called[i]) end
      end
    end

    local ends = redis.call("ZSCORE", inside, user)
    if ends then
      if redis.call("SADD", entered, user) == 1 then
        ends = now + ARGV[7]
        redis.call("ZADD", inside, ends, user)
      end
      return { "inside", tostring(ends) }
    end
    local place = redis.call("ZRANK", line, user)
    if place then return { "waiting", tostring(place + 1) } end
    return { "outside", "" }
  LUA

  Answer = Data.define(:status, :place, :ends_at)

  # Before the sale opens everyone gets a random place, so being there at 9:00
  # is no better than 9:55 and refreshing doesn't help. After that: in order of
  # arrival, behind the lottery (a timestamp is always more than 1).
  def self.join(event, user) = check(event, user, ticket: event.on_sale? ? Time.current.to_f : rand)
  def self.look(event, user) = check(event, user, ticket: "")
  def self.inside?(event, user) = look(event, user).status == "inside"

  # Done shopping: the next person can go in now. Without Redis their turn just
  # ends by itself. That's no reason to tell someone who has paid that it failed.
  def self.leave(event_id, user_id)
    Sidekiq.redis do |redis|
      redis.call("ZREM", "room:#{event_id}:inside", user_id)
      redis.call("SREM", "room:#{event_id}:entered", user_id)
    end
  rescue RedisClient::Error => e
    Rails.logger.warn("Redis is down, user #{user_id} keeps their turn for event #{event_id}: #{e.message}")
  end

  def self.check(event, user, ticket:)
    keys = %w[line inside entered].map { |name| "room:#{event.id}:#{name}" }
    status, value = CHECK.call(keys, [ user.id, Time.current.to_f, event.on_sale? ? "1" : "0", event.shoppers, ticket, SHOW_UP_WITHIN, SHOP_FOR ])
    Answer.new(status:, place: (value.to_i if status == "waiting"), ends_at: (Time.zone.at(value.to_f) if status == "inside"))
  end
  private_class_method :check
end
