# What advertisers read. Only aggregates: one row per ad, window and country.
module Report
  module_function

  def windows(ad, from_ms, to_ms, country)
    scope = AdClick.where(ad_id: ad.id, window_start: Pipeline.time(from_ms)...Pipeline.time(to_ms))
    scope = scope.where(country:) if country
    sums = scope.group(:window_start).pluck(:window_start, Arel.sql("SUM(clicks)::bigint"), Arel.sql("SUM(late_clicks)::bigint"))
                .to_h { |start, clicks, late| [ Pipeline.ms(start), [ clicks, late ] ] }
    final_until = Pipeline.final_until_ms
    window = Pipeline.settings.window_ms
    # Windows without clicks are there too, with 0: a chart needs every point.
    from_ms.step(to_ms - 1, window).map do |start|
      clicks, late = sums.fetch(start, [ 0, 0 ])
      { start: iso(start), clicks:, late_clicks: late, final: start + window <= final_until }
    end
  end

  def top(advertiser, from_ms, to_ms, country, limit)
    scope = AdClick.joins("JOIN ads ON ads.id = ad_clicks.ad_id")
                   .where(ads: { advertiser_id: advertiser.id }, window_start: Pipeline.time(from_ms)...Pipeline.time(to_ms))
    scope = scope.where(country:) if country
    scope.group("ads.id", "ads.name").having("SUM(clicks) > 0").order(Arel.sql("SUM(clicks) DESC, ads.id")).limit(limit)
         .pluck("ads.id", "ads.name", Arel.sql("SUM(clicks)::bigint")) # SUM gives numeric: "5.0" in JSON
         .map { |id, name, clicks| { ad_id: id, name:, clicks: } }
  end

  def pipeline
    checkpoints = Checkpoint.order(:partition).group_by(&:consumer)
    partitions = Array(0...Pipeline.settings.partitions).map do |partition|
      last = Pipeline.redis.call("XREVRANGE", Pipeline.stream(partition), "+", "-", "COUNT", 1).first&.first
      state = Checkpoint::CONSUMERS.to_h do |consumer|
        row = checkpoints.fetch(consumer, []).find { |checkpoint| checkpoint.partition == partition }
        [ consumer.to_sym, consumer_state(row, last) ]
      end
      { partition:, backlog: Pipeline.redis.call("XLEN", Pipeline.stream(partition)), **state }
    end
    { final_until: iso(Pipeline.final_until_ms), window_seconds: Pipeline.settings.window_ms / 1000, partitions: }
  end

  def consumer_state(row, last)
    behind = row && last && Pipeline.after?(last, row.position) ? (Pipeline.id_ms(last) - Pipeline.id_ms(row.position)) / 1000.0 : 0
    { owner: row&.lease_until&.future? ? row.owner : nil, position: row&.position || "0-0", seconds_behind: behind }
  end

  def iso(ms) = Pipeline.time(ms).iso8601(3)
end
