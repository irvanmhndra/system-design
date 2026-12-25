module Metrics
  # "Requests per second with status 500, for each service":
  #
  #   { metric: "requests_total", where: { "status" => "500" }, fn: "rate", window: 60, agg: "sum", by: ["job"] }
  #
  # Always in this order: pick series, make one number out of each window, then put
  # series together. rate before sum: a sum of counters goes down when one restarts.
  class Query
    FUNCTIONS = {
      "last" => ->(samples) { samples.last[1] },
      "avg" => ->(samples) { samples.sum { it[1] } / samples.size },
      "max" => ->(samples) { samples.map { it[1] }.max },
      "min" => ->(samples) { samples.map { it[1] }.min },
      "rate" => ->(samples) { rate(samples) }
    }.freeze
    TOGETHER = { "sum" => :sum.to_proc, "max" => :max.to_proc, "min" => :min.to_proc, "avg" => ->(all) { all.sum / all.size }, "count" => ->(all) { all.size.to_f } }.freeze

    # A counter only grows. If it is smaller than before, its program was restarted and
    # began at zero.
    def self.increase(samples) = samples.each_cons(2).sum { |(_, before), (_, after)| after < before ? after : after - before }

    def self.rate(samples)
      return if samples.size < 2

      increase(samples) / (samples.last[0] - samples.first[0]) * 1000.0
    end

    def self.parse(json)
      raise Invalid, "a query is an object" unless json.is_a?(Hash)

      new(**json.transform_keys(&:to_sym))
    rescue ArgumentError => error
      raise Invalid, error.message
    end

    def initialize(metric:, where: {}, fn: "last", window: 60, agg: nil, by: [], quantile: nil)
      raise Invalid, "fn is one of #{FUNCTIONS.keys.join(", ")}" unless FUNCTIONS.key?(fn)
      raise Invalid, "agg is one of #{TOGETHER.keys.join(", ")}" unless agg.nil? || TOGETHER.key?(agg)
      raise Invalid, "a window is 1 second to 1 day" unless window.is_a?(Numeric) && window.between?(1, 86_400)
      raise Invalid, "a quantile is 0 to 1" unless quantile.nil? || quantile.is_a?(Numeric) && quantile.between?(0, 1)
      raise Invalid, "where is an object, by a list" unless metric.is_a?(String) && where.is_a?(Hash) && by.is_a?(Array)

      @where = where.merge(Labels::NAME => quantile ? "#{metric}_bucket" : metric)
      @fn, @window, @agg, @by, @quantile = quantile ? "rate" : fn, (window * 1000).to_i, agg, by, quantile
    end

    # { labels => value } at one moment.
    def at(store, time) = calculate(store.read(@where, time - @window, time))

    # { labels => [[time, value], …] }, every `step` seconds.
    def range(store, from, to, step)
      # Counted before the list is made: a billion points would keep us busy for minutes.
      raise Invalid, "at most 2000 points" if (to - from) / (step * 1000) > 2000

      steps = (from..to).step((step * 1000).to_i)
      all = store.read(@where, from - @window, to)
      steps.each_with_object({}) do |time, lines|
        inside = all.transform_values { |samples| slice(samples, time - @window, time) }.reject { |_, samples| samples.empty? }
        calculate(inside).each { |labels, value| (lines[labels] ||= []) << [ time, value ] }
      end
    end

    private

    def slice(samples, from, to)
      first = samples.bsearch_index { |time, _| time >= from } or return []
      last = samples.bsearch_index { |time, _| time > to } || samples.size
      samples[first...last]
    end

    def calculate(series)
      values = series.transform_values(&FUNCTIONS.fetch(@fn)).compact
      return quantiles(values) if @quantile
      return values.transform_keys { |labels| labels.except(Labels::NAME) } unless @agg

      values.group_by { |labels, _| labels.slice(*@by) }.transform_values { |pairs| TOGETHER.fetch(@agg).call(pairs.map(&:last)) }
    end

    # A histogram counts how many were at most 0.1 s, at most 0.5 s and so on. Those
    # counts can be added over all servers, and a quantile is calculated at the very end.
    # (The average of the p99 of ten servers isn't the p99 of anything.)
    def quantiles(values)
      values.group_by { |labels, _| labels.slice(*@by) }.transform_values do |pairs|
        buckets = pairs.group_by { |labels, _| labels.fetch("le").then { it == "+Inf" ? Float::INFINITY : it.to_f } }.transform_values { |same| same.sum(&:last) }.sort
        self.class.quantile(@quantile, buckets)
      end.compact
    end

    # buckets: [[upper bound, how many up to it], …]. Inside a bucket we don't know more,
    # so we act as if they were spread evenly.
    def self.quantile(share, buckets)
      total = buckets.last&.last
      return if total.nil? || total.zero? || buckets.last[0].finite?

      wanted = share * total
      index = buckets.index { |_, count| count >= wanted }
      upper, count = buckets[index]
      lower, before = index.zero? ? [ 0.0, 0.0 ] : buckets[index - 1]
      return lower if upper.infinite? # more than the largest bound, that is all we know
      return upper if count == before

      lower + (upper - lower) * (wanted - before) / (count - before)
    end
  end
end
