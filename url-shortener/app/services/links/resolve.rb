module Links
  # The hot path: code -> long URL, served from Redis whenever possible.
  #
  # Reads outnumber writes ~100:1, so the cache does most of the work:
  #   - hit:  one Redis GET, no database
  #   - miss: one DB query, then cached (TTL never longer than the link lives)
  #   - unknown code: cached as "missing" for a short time, so bots guessing
  #     random codes can't hammer the database
  #   - Redis down: every request asks the database. Slower, but links keep working.
  module Resolve
    TTL = 1.day
    MISSING = "__missing__"
    MISSING_TTL = 60.seconds

    module_function

    def call(code)
      cached = RedisStore.optional { redis.get(key(code)) }
      return (cached == MISSING ? nil : cached) if cached

      link = Link.find_by(code:)
      if link.nil? || link.expired?
        # nx: if the link was created since we looked, `remember` has already
        # written the real URL, and "missing" must not replace it.
        RedisStore.optional { redis.set(key(code), MISSING, ex: MISSING_TTL.to_i, nx: true) }
        return nil
      end

      remember(link)
      link.long_url
    end

    # Also called when a link is created: somebody may have tried its code
    # a moment ago, and then "missing" is cached.
    def remember(link)
      ttl = link.expires_at ? [ (link.expires_at - Time.current).ceil, TTL.to_i ].min : TTL.to_i
      RedisStore.optional { redis.set(key(link.code), link.long_url, ex: ttl) } if ttl.positive?
    end

    def key(code) = "link:#{code}"
    def redis = RedisStore.client
  end
end
