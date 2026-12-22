# "At most 3 marketing messages a day" per person, over a sliding 24 hours.
#
# A sorted set per user: member = delivery id, score = when. Counting and adding
# in one script means two workers can't both take the last slot. A retry finds
# its own id already there and doesn't use up a second slot.
module FrequencyCap
  LIMIT = 3
  WINDOW = 24.hours

  TAKE = RedisScript.new(<<~LUA)
    redis.call("ZREMRANGEBYSCORE", KEYS[1], "-inf", ARGV[1] - ARGV[2])
    if redis.call("ZSCORE", KEYS[1], ARGV[4]) then return 1 end
    if redis.call("ZCARD", KEYS[1]) >= tonumber(ARGV[3]) then return 0 end
    redis.call("ZADD", KEYS[1], ARGV[1], ARGV[4])
    redis.call("EXPIRE", KEYS[1], ARGV[2])
    return 1
  LUA

  def self.take?(user_id, delivery_id)
    TAKE.call([ "cap:#{user_id}" ], [ Time.current.to_f, WINDOW.to_i, LIMIT, delivery_id ]) == 1
  end
end
