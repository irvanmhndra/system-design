# What one person searched for lately: only for them, so it never goes into the
# shared answers (which are cached for everybody). The browser merges the two.
module History
  KEEP = 50
  DAYS = 30

  module_function

  def key(session_id) = Typeahead.key("history", Digest::SHA256.hexdigest(session_id)[0, 32])

  def add(session_id, phrase)
    Typeahead.redis.pipelined do |redis|
      redis.call("ZADD", key(session_id), Time.now.to_f, phrase)
      redis.call("ZREMRANGEBYRANK", key(session_id), 0, -KEEP - 1)
      redis.call("EXPIRE", key(session_id), DAYS * 86_400)
    end
  end

  def matching(session_id, prefix, limit)
    Typeahead.redis.call("ZREVRANGE", key(session_id), 0, -1).select { |phrase| phrase.start_with?(prefix) }.first(limit)
  end

  def clear(session_id) = Typeahead.redis.call("DEL", key(session_id))
end
