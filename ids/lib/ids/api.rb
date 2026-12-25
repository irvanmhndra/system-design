module Ids
  # POST /v1/ids?count=100    {"ids": ["305441741123584", ...]}
  # GET  /v1/ids/:id          {"time": "...", "worker": 3, "sequence": 0}
  #
  # Ids are strings in JSON. JavaScript has only doubles, and above 2**53 it rounds:
  # the browser would ask for somebody else's order.
  class Api
    MOST = 10_000

    def initialize(worker) = @worker = worker

    def call(env)
      case [ env["REQUEST_METHOD"], env["PATH_INFO"] ]
      in "POST", "/v1/ids" then create(Rack::Utils.parse_query(env["QUERY_STRING"])["count"] || "1")
      in "GET", %r{\A/v1/ids/(\d{1,19})\z} then show($1.to_i)
      else reply(404, error: "not found")
      end
    rescue Unavailable => error
      reply(503, error: error.message)
    end

    private

    def create(count)
      return reply(400, error: "count must be 1 to #{MOST}") unless count.to_s.match?(/\A\d{1,5}\z/) && count.to_i.between?(1, MOST)

      reply(200, ids: @worker.next_ids(count.to_i).map(&:to_s))
    end

    def show(id)
      return reply(404, error: "not found") if id >= 2**63

      parts = Layout.unpack(id)
      reply(200, **parts, time: Time.at(0, parts[:time], :millisecond, in: "UTC").iso8601(3))
    end

    def reply(status, body) = [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(body) ] ]
  end
end
