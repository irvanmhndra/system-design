# Builds Discover Weekly: once a week, 30 tracks per listener that the
# listener has never played, from what people with the same taste play.
#
# Two steps, both resumable:
#
# 1. Neighbours. Two tracks are alike when the same listeners like both
#    (item-to-item collaborative filtering, cosine over co-listeners). Done in
#    one SQL statement, where the plays are, and kept for the week.
# 2. Playlists, a batch of listeners at a time. Each batch is written in one
#    transaction together with the cursor, so a build that dies goes on where
#    it stopped and never writes a listener twice.
#
# Listeners keep seeing last week's playlists until the whole week is done:
# the week becomes visible by one UPDATE of its status.
class Recommender
  SIZE = 30
  PER_ARTIST = 2
  HISTORY = 90.days
  # Measured on 2,000 simulated listeners (README, "Measuring it"): with 20 the
  # neighbours were mostly tracks the listener already knew; 50 lifted the hit
  # rate from 65% to 77%, 100 only to 80% at 1.5 times the build time.
  NEIGHBORS = 50
  # A listener's taste: the tracks they streamed most, at most this many, so a
  # heavy listener's 3,000 tracks don't outweigh everybody else.
  TASTE_TRACKS = 50
  # Fewer listeners in common than this is chance, not likeness.
  MIN_CO_LISTENERS = 2
  NEW_RELEASE_DAYS = 14
  NEW_RELEASES = 2
  NEW_RELEASE_SLOTS = [ 2, 7 ].freeze
  POPULAR = 1_000
  BATCH = 500

  # Weeks start on Monday, in UTC.
  def self.week_of(time) = time.to_date.beginning_of_week

  def self.build(week, batch: BATCH, max_batches: nil)
    new(week).build(batch:, max_batches:)
  end

  def initialize(week)
    @week = week.to_date
    @until = @week.to_time(:utc)
    @from = @until - HISTORY
  end

  def build(batch:, max_batches: nil)
    run = RecommendationRun.create_or_find_by!(week: @week)
    return run if run.status == "done"

    popularity!
    neighbors!
    batches = 0
    while (max_batches.nil? || batches < max_batches) && playlists!(batch)
      batches += 1
    end
    publish! if max_batches.nil? || batches < max_batches
    run.reload
  end

  # The tracks for a listener the build doesn't know yet (signed up since):
  # what is popular in the genres they picked.
  def self.for_new_listener(user, week)
    new(week).assemble(user_id: user.id, genres: user.genres, liked_genres: [], similar: [], new_releases: [], heard: Set.new)
  end

  def assemble(user_id:, genres:, liked_genres:, similar:, new_releases:, heard:)
    taken = Set.new(heard)
    per_artist = Hash.new(0)
    take = lambda do |list, track_id, artist_id, because, limit|
      return if list.size >= limit || taken.include?(track_id) || per_artist[artist_id] >= PER_ARTIST

      taken << track_id
      per_artist[artist_id] += 1
      list << [ track_id, because ]
    end

    # New tracks of artists the listener likes have no listeners in common
    # with anything yet, so the neighbours can't find them: they get fixed places.
    fresh = []
    new_releases.each { |track_id, artist_id| take.(fresh, track_id, artist_id, "new_release", NEW_RELEASES) }
    room = SIZE - fresh.size
    picks = []
    similar.each { |track_id, artist_id| take.(picks, track_id, artist_id, "similar_listeners", room) }
    wanted = (genres | liked_genres).presence
    popular.each do |track_id, artist_id, genre|
      take.(picks, track_id, artist_id, "popular_in_genre", room) if wanted.nil? || wanted.include?(genre)
    end
    fresh.zip(NEW_RELEASE_SLOTS).each { |pick, slot| picks.insert([ slot, picks.size ].min, pick) }
    picks.each_with_index.map { |(track_id, because), position| { week: @week, user_id:, position:, track_id:, because: } }
  end

  private

  def taste_sql(users: nil)
    only = users ? "AND user_id IN (#{users.map { |id| Integer(id) }.join(',')})" : ""
    <<~SQL
      taste AS (
        SELECT user_id, track_id,
               count(*) FILTER (WHERE ms_played >= #{Play::STREAM_MS}) AS streams,
               count(*) FILTER (WHERE ms_played < #{Play::STREAM_MS} AND reason = 'skipped') AS skips
        FROM plays
        WHERE started_at >= :from AND started_at < :until #{only}
        GROUP BY 1, 2
      ),
      liked AS (
        SELECT user_id, track_id, streams FROM (
          SELECT *, row_number() OVER (PARTITION BY user_id ORDER BY streams DESC, track_id) AS rank
          FROM taste WHERE streams > skips
        ) t
        WHERE rank <= #{TASTE_TRACKS}
      )
    SQL
  end

  def binds = { from: @from, until: @until, week: @week }

  def execute(sql) = RecommendationRun.connection.exec_query(RecommendationRun.sanitize_sql([ sql, binds ]))

  # Streams of each track in the week before, which search ranks by. One
  # statement, and a track nobody played any more goes back to 0.
  def popularity!
    Track.connection.update(Track.sanitize_sql([ <<~SQL, binds ]))
      UPDATE tracks t SET popularity = coalesce(s.n, 0)
      FROM tracks t2
      LEFT JOIN (
        SELECT track_id, count(*) AS n FROM plays
        WHERE started_at >= (:until)::timestamp - interval '7 days' AND started_at < :until AND ms_played >= #{Play::STREAM_MS}
        GROUP BY 1
      ) s ON s.track_id = t2.id
      WHERE t.id = t2.id AND t.popularity IS DISTINCT FROM coalesce(s.n, 0)
    SQL
  end

  # Step 1, once per week.
  def neighbors!
    RecommendationRun.transaction do
      run = RecommendationRun.lock.find(@week)
      return if run.neighbors.positive?

      inserted = RecommendationRun.connection.update(RecommendationRun.sanitize_sql([ <<~SQL, binds ]))
        WITH #{taste_sql},
        counts AS (SELECT track_id, count(*) AS n FROM liked GROUP BY 1),
        pairs AS (
          SELECT a.track_id, b.track_id AS neighbor_id, count(*) AS together
          FROM liked a
          JOIN liked b ON b.user_id = a.user_id AND b.track_id <> a.track_id
          GROUP BY 1, 2
          HAVING count(*) >= #{MIN_CO_LISTENERS}
        ),
        scored AS (
          SELECT p.track_id, p.neighbor_id, p.together / sqrt(ca.n * cb.n) AS similarity
          FROM pairs p
          JOIN counts ca ON ca.track_id = p.track_id
          JOIN counts cb ON cb.track_id = p.neighbor_id
        ),
        ranked AS (
          SELECT *, row_number() OVER (PARTITION BY track_id ORDER BY similarity DESC, neighbor_id) AS rank
          FROM scored
        )
        INSERT INTO track_neighbors (week, track_id, neighbor_id, similarity)
        SELECT :week, track_id, neighbor_id, similarity FROM ranked WHERE rank <= #{NEIGHBORS}
      SQL
      run.update!(neighbors: inserted)
    end
  end

  # Step 2: the next batch of listeners. False when there are none left.
  def playlists!(size)
    RecommendationRun.transaction do
      run = RecommendationRun.lock.find(@week)
      users = User.where(id: (run.next_user_id + 1)..).where(created_at: ...@until)
                  .order(:id).limit(size).pluck(:id, :genres)
      return false if users.empty?

      ids = users.map(&:first)
      rows = users.flat_map { |id, genres| assemble(user_id: id, genres:, **signals(ids).fetch(id)) }
      DiscoverWeeklyEntry.insert_all!(rows) if rows.any?
      run.update!(next_user_id: ids.last, playlists: run.playlists + users.size)
      true
    end
  end

  # What one batch of listeners liked, skipped and heard, in four queries.
  def signals(ids)
    @signals ||= {}
    return @signals if (ids - @signals.keys).empty?

    @signals = ids.index_with { { liked_genres: [], similar: [], new_releases: [], heard: Set.new } }
    execute(<<~SQL).rows.each { |user, track, artist| @signals[user][:similar] << [ track, artist ] }
      WITH #{taste_sql(users: ids)},
      disliked AS (SELECT user_id, track_id FROM taste WHERE skips > streams),
      signal AS (
        SELECT l.user_id, n.neighbor_id AS track_id, (1 + ln(l.streams)) * n.similarity AS weight
        FROM liked l JOIN track_neighbors n ON n.week = :week AND n.track_id = l.track_id
        UNION ALL
        -- Skipping a track says "less like this".
        SELECT d.user_id, n.neighbor_id, -0.5 * n.similarity
        FROM disliked d JOIN track_neighbors n ON n.week = :week AND n.track_id = d.track_id
      )
      SELECT s.user_id, s.track_id, t.artist_id
      FROM (SELECT user_id, track_id, sum(weight) AS score FROM signal GROUP BY 1, 2 HAVING sum(weight) > 0) s
      JOIN tracks t ON t.id = s.track_id
      ORDER BY s.user_id, s.score DESC, s.track_id
    SQL
    execute(<<~SQL).rows.each { |user, genre| @signals[user][:liked_genres] << genre }
      WITH #{taste_sql(users: ids)}
      SELECT DISTINCT l.user_id, t.genre FROM liked l JOIN tracks t ON t.id = l.track_id
    SQL
    execute(<<~SQL).rows.each { |user, track, artist| @signals[user][:new_releases] << [ track, artist ] }
      WITH #{taste_sql(users: ids)}
      SELECT DISTINCT l.user_id, fresh.id, fresh.artist_id, fresh.released_on
      FROM liked l
      JOIN tracks t ON t.id = l.track_id
      JOIN tracks fresh ON fresh.artist_id = t.artist_id
      WHERE fresh.released_on >= (:until)::date - #{NEW_RELEASE_DAYS} AND fresh.released_on < (:until)::date
      ORDER BY l.user_id, fresh.released_on DESC, fresh.id
    SQL
    Play.where(user_id: ids, started_at: ...@until).distinct.pluck(:user_id, :track_id)
        .each { |user, track| @signals[user][:heard] << track }
    @signals
  end

  # The most streamed tracks of the week before, for listeners without much
  # history and to fill a short list.
  def popular
    @popular ||= Play.joins(:track)
                     .where(started_at: (@until - 7.days)...@until, ms_played: Play::STREAM_MS..)
                     .group("tracks.id", "tracks.artist_id", "tracks.genre")
                     .order(Arel.sql("count(*) DESC, tracks.id"))
                     .limit(POPULAR).pluck("tracks.id", "tracks.artist_id", "tracks.genre")
  end

  # Makes the week visible, and drops the weeks nobody can see any more: all
  # but the one before (kept so a bad week can be taken back).
  def publish!
    RecommendationRun.transaction do
      run = RecommendationRun.lock.find(@week)
      return if run.status == "done"

      run.update!(status: "done", finished_at: Time.current)
      keep = RecommendationRun.where(status: "done").where(week: ...@week).maximum(:week)
      RecommendationRun.where(week: ...@week).where.not(week: keep).delete_all
    end
  end
end
