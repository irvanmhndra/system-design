# Counts clicks per ad, window and country, using the time of the click (event
# time), not the time it arrived.
#
# Clicks don't arrive in order: phones are offline, retries come later. So when is
# a window done? The watermark guesses: "nothing older than 15 seconds before the
# newest click will still come". Windows that end before it are final. Clicks
# that still come for them are counted anyway, and marked late.
class Aggregator < StreamConsumer
  KIND = "aggregator".freeze

  attr_reader :watermark

  private

  def loaded(row)
    @watermark = row["watermark_ms"]
    @newest = @watermark + lateness
    @trimmed_at = nil
  end

  def handle(entries)
    window = Pipeline.settings.window_ms
    rows = Hash.new { |hash, key| hash[key] = [ 0, 0 ] }
    newest = @newest
    entries.each do |_, click|
      start = click["at"] - (click["at"] % window)
      counts = rows[[ click["ad"], start, click["c"] ]]
      counts[0] += 1
      # Compared with the watermark already committed, not the one this batch
      # moves. A window that anybody may have seen as final is behind that one.
      counts[1] += 1 if start + window <= @watermark
      newest = [ newest, click["at"] ].max
    end
    # Thousands of clicks of a popular ad become one row update.
    watermark = [ @watermark, newest - lateness ].max
    ActiveRecord::Base.transaction do
      advance!(entries.last.first, watermark_ms: watermark)
      AdClick.add(rows)
    end
    @position = entries.last.first
    @watermark = watermark
    @newest = newest
    trim
  end

  # A partition without traffic would hold back every window forever, because the
  # slowest partition decides. When it's empty, its watermark follows the clock.
  def renew(now)
    watermark = [ @watermark, now - lateness ].max
    advance!(position, watermark_ms: watermark)
    @watermark = watermark
    trim
  end

  # Forgets what both the aggregator and the archiver have handled.
  def trim
    now = Pipeline.now_ms
    return if @trimmed_at && now - @trimmed_at < 1000

    archived = Checkpoint.where(consumer: "archiver", partition:).pick(:position) || "0-0"
    upto = Pipeline.after?(archived, position) ? position : archived
    Pipeline.redis.call("XTRIM", Pipeline.stream(partition), "MINID", upto)
    @trimmed_at = now
  end

  def lateness = Pipeline.settings.lateness_ms
end
