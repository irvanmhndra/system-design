# Accepts clicks from browsers and apps. It does as little as possible: check,
# remember the id, append to the log. Counting happens later, elsewhere.
class Ingest
  MAX_BATCH = 500
  MAX_AGE_MS = 7 * 86_400_000
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  COUNTRY = /\A[A-Z]{2}\z/

  # Per click: "not seen yet" and "append it" in one step, or a retry that comes
  # at the same moment as the first try could be appended twice. A full partition
  # takes nothing: memory is limited, and the client will try again.
  SCRIPT = RedisScript.new(<<~LUA)
    if redis.call('XLEN', KEYS[1]) >= tonumber(ARGV[2]) then return {-1} end
    local answers = {}
    for i = 2, #KEYS do
      if redis.call('SET', KEYS[i], '1', 'NX', 'EX', ARGV[1]) then
        redis.call('XADD', KEYS[1], '*', 'c', ARGV[i + 1])
        answers[#answers + 1] = 1
      else
        answers[#answers + 1] = 0
      end
    end
    return answers
  LUA

  def self.call(clicks) = new.call(clicks)

  # Returns one status per click, in order.
  def call(clicks)
    received_ms = Pipeline.now_ms
    statuses = Array.new(clicks.size)
    partitions = Hash.new { |hash, partition| hash[partition] = [] }
    clicks.each_with_index do |click, index|
      parsed = parse(click, received_ms)
      parsed.is_a?(String) ? statuses[index] = parsed : partitions[Pipeline.partition_for(parsed[:id])] << [ index, parsed ]
    end

    partitions.each do |partition, list|
      keys = [ Pipeline.stream(partition), *list.map { |_, click| Pipeline.seen(partition, click[:id]) } ]
      args = [ Pipeline.settings.dedup_seconds, Pipeline.settings.max_backlog, *list.map { |_, click| JSON.generate(click) } ]
      answers = SCRIPT.call(keys, args)
      list.each_with_index do |(index, _), i|
        statuses[index] = answers == [ -1 ] ? "retry_later" : (answers[i] == 1 ? "accepted" : "duplicate")
      end
    end
    clicks.zip(statuses).map { |click, status| { click_id: click.is_a?(Hash) && click["click_id"].is_a?(String) ? click["click_id"] : nil, status: } }
  end

  private

  def parse(click, received_ms)
    return "invalid" unless click.is_a?(Hash)

    id = click["click_id"]
    return "invalid" unless id.is_a?(String) && id.match?(UUID)

    ad = click["ad_id"]
    ad = Integer(ad, 10, exception: false) if ad.is_a?(String)
    return "invalid" unless ad.is_a?(Integer) && ad.positive?
    return "unknown_ad" unless AdDirectory.known?(ad)

    country = click.fetch("country", "ZZ")
    return "invalid" unless country.is_a?(String) && country.match?(COUNTRY)

    at = occurred_ms(click["occurred_at"]) or return "invalid"
    # A phone's clock can be ahead. A click from the future would push the
    # watermark ahead and make everyone else's clicks late, so the server's time wins.
    at = [ at, received_ms ].min
    return "too_old" if at < received_ms - MAX_AGE_MS

    { id: id.downcase, ad:, c: country, at:, rt: received_ms }
  end

  def occurred_ms(value)
    value.is_a?(String) ? Pipeline.ms(Time.iso8601(value)) : nil
  rescue ArgumentError
    nil
  end
end
