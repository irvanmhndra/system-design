module Links
  # The hot path: code -> long URL, served from Redis whenever possible.
  #
  # Reads outnumber writes ~100:1, so the cache does most of the work:
  #   - hit:  one Redis GET, no database
  #   - miss: one DB query, then cached (TTL never longer than the link lives)
  #   - unknown code: cached as "missing" for a short time, so bots guessing
  #     random codes can't hammer the database
  module Resolve
    TTL = 1.day
    MISSING = "__missing__"
    MISSING_TTL = 60.seconds

    module_function

    def call(code)
      cached = redis.get(key(code))
      return (cached == MISSING ? nil : cached) if cached

      link = Link.find_by(code:)
      if link.nil? || link.expired?
        redis.set(key(code), MISSING, ex: MISSING_TTL.to_i)
        return nil
      end

      ttl = link.expires_at ? [ (link.expires_at - Time.current).ceil, TTL.to_i ].min : TTL.to_i
      redis.set(key(code), link.long_url, ex: ttl)
      link.long_url
    end

    def forget(code) = redis.del(key(code))
    def key(code) = "link:#{code}"
    def redis = RedisStore.client
  end
end
