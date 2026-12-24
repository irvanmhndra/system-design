# The monthly settlement: which plays count as streams, and how the month's
# money is split between the rights holders.
#
# Every unsettled play that started before the end of the month is decided in
# one transaction, together with the statement it belongs to. A play that
# arrives after its month was settled (offline listening) is simply still
# unsettled, so the next statement takes it: it is paid late, but once.
class Royalties
  PRICE_IDR = 54_990          # one subscription, one month
  PAYOUT_SHARE = Rational(7, 10) # what goes to rights holders
  # More repeats of one track by one listener in one day are not paid: looping
  # a song all day is how a stream farm looks.
  DAILY_REPEATS = 10
  # More streams than this by one listener in one day can't be a person: a
  # stream is at least 30 seconds and a day has 2,880 of those.
  MACHINE_DAY = 1_000

  def self.settle(month) = new(month).settle

  def initialize(month)
    @month = month.to_date.beginning_of_month
    @month_end = @month.next_month
  end

  def settle
    # Settling early would push the rest of the month's plays into the next
    # statement as if they were late.
    if @month_end > Time.current
      raise AppError.new("month_not_over", "#{@month.strftime('%Y-%m')} isn't over yet", :conflict)
    end

    Statement.transaction do
      # One settlement at a time: a second one waits, then finds the first.
      Statement.connection.execute("SELECT pg_advisory_xact_lock(hashtext('royalties.settle'))")
      existing = Statement.find_by(month: @month) and return existing

      latest = Statement.maximum(:month)
      if latest && latest > @month
        raise AppError.new("out_of_order", "#{@month.strftime('%Y-%m')} comes before the last statement, #{latest.strftime('%Y-%m')}", :conflict)
      end

      statement = Statement.create!(month: @month, subscribers:, pool_idr: 0, streams: 0, late_streams: 0)
      decide(statement)
      split(statement)
      totals = Play.where(statement_id: statement.id, counted: true)
      statement.update!(
        pool_idr: pool,
        streams: totals.count,
        late_streams: totals.where(started_at: ...@month).count,
        not_counted: Play.where(statement_id: statement.id, counted: false).group(:not_counted_because).count
      )
      statement
    end
  end

  private

  # Everybody who had an account before the month ended paid for it.
  def subscribers = User.where(created_at: ...@month_end).count

  def pool = (subscribers * PRICE_IDR * PAYOUT_SHARE).floor

  # Marks every unsettled play up to the end of the month as counted or not,
  # with the reason, and ties it to this statement.
  def decide(statement)
    sql = <<~SQL
      WITH candidates AS (
        SELECT id, user_id, track_id, started_at, ms_played,
               date_trunc('day', started_at) AS day
        FROM plays
        WHERE statement_id IS NULL AND started_at < :month_end
      ),
      -- A day is judged by all its plays, including ones a statement already took.
      machine_days AS (
        SELECT p.user_id, date_trunc('day', p.started_at) AS day
        FROM plays p
        JOIN (SELECT DISTINCT user_id, day FROM candidates) d
          ON d.user_id = p.user_id AND p.started_at >= d.day AND p.started_at < d.day + interval '1 day'
        WHERE p.ms_played >= :stream_ms
        GROUP BY 1, 2
        HAVING count(*) > :machine_day
      ),
      -- Repeats a previous statement already paid for use up the day's allowance.
      paid_before AS (
        SELECT p.user_id, p.track_id, date_trunc('day', p.started_at) AS day, count(*) AS n
        FROM plays p
        JOIN (SELECT DISTINCT user_id, track_id, day FROM candidates) d
          ON d.user_id = p.user_id AND d.track_id = p.track_id
         AND p.started_at >= d.day AND p.started_at < d.day + interval '1 day'
        WHERE p.counted
        GROUP BY 1, 2, 3
      ),
      ranked AS (
        SELECT c.id, c.ms_played,
               m.user_id IS NOT NULL AS machine,
               coalesce(b.n, 0) + row_number() OVER (
                 PARTITION BY c.user_id, c.track_id, c.day, c.ms_played >= :stream_ms
                 ORDER BY c.started_at, c.id
               ) AS repeat
        FROM candidates c
        LEFT JOIN machine_days m ON m.user_id = c.user_id AND m.day = c.day
        LEFT JOIN paid_before b ON b.user_id = c.user_id AND b.track_id = c.track_id AND b.day = c.day
      ),
      decided AS (
        SELECT id,
               CASE
                 WHEN ms_played < :stream_ms THEN 'too_short'
                 WHEN machine THEN 'machine_like_day'
                 WHEN repeat > :daily_repeats THEN 'over_daily_repeats'
               END AS because
        FROM ranked
      )
      UPDATE plays p
      SET statement_id = :statement_id, counted = d.because IS NULL, not_counted_because = d.because
      FROM decided d
      WHERE p.id = d.id
    SQL
    Play.connection.update(Play.sanitize_sql([ sql, {
      month_end: @month_end, stream_ms: Play::STREAM_MS, machine_day: MACHINE_DAY,
      daily_repeats: DAILY_REPEATS, statement_id: statement.id
    } ]))
  end

  # Writes one line per rights holder: the pro-rata amount (what is paid) and
  # the user-centric amount (shown for comparison).
  def split(statement)
    per_listener = Play.where(statement_id: statement.id, counted: true)
                       .joins(track: :artist)
                       .group(:user_id, "artists.rights_holder_id").count
    streams = Hash.new(0)
    per_listener.each { |(_, holder), n| streams[holder] += n }
    return if streams.empty?

    money = pool
    pro_rata = Royalties.apportion(money, streams.transform_values { |n| Rational(n) })
    user_centric = Royalties.apportion(money, user_centric_shares(per_listener, streams))

    lines = streams.keys.map do |holder|
      { statement_id: statement.id, rights_holder_id: holder, streams: streams[holder],
        amount_idr: pro_rata.fetch(holder), user_centric_idr: user_centric.fetch(holder) }
    end
    StatementLine.insert_all!(lines)
  end

  # User-centric: each listener's own payment goes to what that listener
  # played. Money of listeners who played nothing countable is split like the
  # pro-rata pool, so both models pay out the same total.
  def user_centric_shares(per_listener, streams)
    by_listener = Hash.new { |hash, key| hash[key] = {} }
    per_listener.each { |(user, holder), n| by_listener[user][holder] = n }

    total = streams.values.sum
    silent = subscribers - by_listener.size
    shares = streams.transform_values { |n| Rational(n, total) * silent }
    by_listener.each_value do |holders|
      sum = holders.values.sum
      holders.each { |holder, n| shares[holder] += Rational(n, sum) }
    end
    shares
  end

  # Splits a whole number of rupiah in proportion to the weights, so that the
  # parts add up to exactly the total (largest remainder): floor every share,
  # then give the rupiah left over to the largest remainders, ties by key.
  def self.apportion(total, weights)
    sum = weights.values.sum
    exact = weights.transform_values { |w| total * w / sum }
    parts = exact.transform_values(&:floor)
    left = total - parts.values.sum
    exact.sort_by { |key, value| [ -(value - value.floor), key ] }.first(left).each { |key, _| parts[key] += 1 }
    parts
  end
end
