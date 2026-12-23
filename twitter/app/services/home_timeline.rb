# The home timeline: "newest tweets from everyone I follow".
#
# Hybrid fan-out (what Twitter actually does):
#   * Normal authors — FAN-OUT ON WRITE. When they tweet, FanOutTweetJob pushes
#     the tweet id into each follower's Redis list. Reading = one LRANGE. Cheap
#     reads, which matters because reads outnumber writes ~100:1.
#   * Celebrities (followers >= User::CELEBRITY_THRESHOLD) — FAN-OUT ON READ.
#     Pushing one tweet into 50M lists is too slow, so we skip it and merge
#     their recent tweets in when a follower opens the timeline.
#
# The Redis list is a cache, not the source of truth: it holds only ids, is
# rebuilt from Postgres when missing, and only active users have one.
class HomeTimeline
  SIZE = 800 # Twitter keeps ~800 ids per timeline; older pages come from elsewhere
  TTL = 3.days.to_i # inactive users' timelines expire, so fan-out skips them
  REBUILD_TRIES = 3
  SENTINEL = "0" # an empty Redis list doesn't exist; this keeps "rebuilt, but empty" cached

  def self.key(user_id) = "timeline:#{user_id}"

  # Fan-out side. LPUSHX only pushes if the list already exists: users who
  # haven't opened the app recently cost nothing; they get a rebuild instead.
  def self.push(user_ids, tweet_id)
    RedisStore.client.pipelined do |r| # one round trip for the whole batch
      user_ids.each do |uid|
        r.lpushx(key(uid), tweet_id.to_s)
        r.ltrim(key(uid), 0, SIZE - 1)
      end
    end
  end

  # Called when who-I-follow changes; next read rebuilds.
  def self.invalidate(user_id) = RedisStore.client.del(key(user_id))

  def initialize(user)
    @user = user
    @key = self.class.key(user.id)
  end

  # Keyset pagination: `before` is the last tweet id of the previous page.
  # Snowflake ids are time-ordered, so "older than" is simply "id <".
  # Returns [tweet_ids, next_cursor].
  def page(before: nil, limit: 20)
    ids = (cached_ids + celebrity_tweet_ids(before, limit))
      .select { |id| before.nil? || id < before }
      .sort.reverse # fan-out jobs can finish out of order; ids restore time order
      .uniq # a retried job may have pushed the same id twice
      .first(limit)
    [ ids, ids.size == limit ? ids.last : nil ]
  end

  private

  def cached_ids
    redis = RedisStore.client
    raw = redis.lrange(@key, 0, -1)
    if raw.empty?
      raw = rebuild
    else
      redis.expire(@key, TTL) # still active: keep it warm
    end
    raw.map(&:to_i).reject(&:zero?)
  end

  # Cache miss: recompute from Postgres (uses the tweets(user_id, id) index).
  # Celebrities are left out here too — they're always merged at read time.
  #
  # Between reading Postgres and writing the list, a tweet can be posted (its
  # push finds no list and does nothing) or a follow can delete a list that isn't
  # there yet. Both would stay missing for days. So: write, then read again. From
  # the moment the list exists, pushes land in it; anything earlier is in the
  # second read.
  def rebuild
    values = recent_from_postgres
    REBUILD_TRIES.times do
      RedisStore.client.multi do |m|
        m.del(@key)
        m.rpush(@key, values)
        m.expire(@key, TTL)
      end
      again = recent_from_postgres
      break if again == values

      values = again
    end
    values
  end

  def recent_from_postgres
    ActiveRecord::Base.uncached do # Rails would answer the second read from the first one's result
      authors = @user.followees.where(followers_count: ...User::CELEBRITY_THRESHOLD).pluck(:id) << @user.id
      Tweet.where(user_id: authors).order(id: :desc).limit(SIZE).pluck(:id).map(&:to_s) << SENTINEL
    end
  end

  def celebrity_tweet_ids(before, limit)
    celebs = @user.followees.where(followers_count: User::CELEBRITY_THRESHOLD..).pluck(:id)
    return [] if celebs.empty?

    scope = Tweet.where(user_id: celebs).order(id: :desc).limit(limit)
    scope = scope.where(id: ...before) if before
    scope.pluck(:id)
  end
end
