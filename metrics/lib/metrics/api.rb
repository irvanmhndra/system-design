module Metrics
  # POST /v1/query  {"metric": "requests_total", "fn": "rate", "window": 60, "agg": "sum", "by": ["job"], "time": 1766650000000}
  # POST /v1/range  the same with "from", "to" (ms) and "step" (s)
  # GET  /v1/alerts
  # GET  /metrics   our own numbers: somebody has to watch us too
  class Api
    def initialize(store, alerts, clock: -> { Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) })
      @store, @alerts, @clock = store, alerts, clock
    end

    def call(env)
      case [ env["REQUEST_METHOD"], env["PATH_INFO"] ]
      in "POST", "/v1/query"
        body = parse(env)
        time = whole(body.delete("time") || @clock.call)
        reply(200, Query.parse(body).at(@store, time).map { |labels, value| { labels:, value: number(value) } })
      in "POST", "/v1/range"
        body = parse(env)
        from, to, step = body.delete("from"), body.delete("to"), body.delete("step")
        raise Invalid, "a step is at least a second" unless step.is_a?(Numeric) && step >= 1

        lines = Query.parse(body).range(@store, whole(from), whole(to), step)
        reply(200, lines.map { |labels, points| { labels:, points: points.map { |time, value| [ time, number(value) ] } } })
      in "GET", "/v1/alerts" then reply(200, @alerts.active)
      in "GET", "/metrics" then [ 200, { "content-type" => "text/plain" }, [ @store.stats.map { |name, value| "metrics_#{name} #{value}\n" }.join ] ]
      else reply(404, { error: "not found" })
      end
    rescue Invalid => error
      reply(422, { error: error.message })
    end

    private

    def parse(env)
      body = JSON.parse(env["rack.input"]&.read(100_000).to_s)
      body.is_a?(Hash) ? body : raise(Invalid, "an object, please")
    rescue JSON::ParserError
      raise Invalid, "not JSON"
    end

    def whole(time) = time.is_a?(Integer) ? time : raise(Invalid, "times are in milliseconds")
    def number(value) = value.finite? ? value : value.to_s
    def reply(status, body) = [ status, { "content-type" => "application/json" }, [ JSON.generate(body) ] ]
  end
end
