module Leaderboard
  # POST /v1/matches/:match/results          {"player": "ann", "points": 30}, from game servers only
  # GET  /v1/boards/:board/top?count=10      board: all, week or day
  # GET  /v1/boards/:board/players/:player?around=2
  # GET  /v1/boards/:board/players?ids=a,b   among friends
  class Api
    def initialize(service) = @service = service

    def call(env)
      query = Rack::Utils.parse_query(env["QUERY_STRING"])
      ranks = @service.ranks
      case [ env["REQUEST_METHOD"], env["PATH_INFO"] ]
      in "POST", %r{\A/v1/matches/([^/]+)/results\z}
        match = $1
        body = parse(env["rack.input"]&.read(10_000))
        reply(200, @service.record(match, body["player"], body["points"]))
      in "GET", %r{\A/v1/boards/(\w+)/top\z}
        board = @service.board($1)
        reply(200, players: ranks.top(board, number(query["count"] || "10", 1..100)), total: ranks.size(board))
      in "GET", %r{\A/v1/boards/(\w+)/players/([\w-]+)\z}
        name, player = $1, $2
        rows = ranks.around(@service.board(name), player, number(query["around"] || "0", 0..50))
        rows ? reply(200, players: rows) : reply(404, error: "#{player} isn't on this board")
      in "GET", %r{\A/v1/boards/(\w+)/players\z}
        board, ids = @service.board($1), query["ids"].to_s.split(",")
        raise Invalid, "ids: 1 to 500 players" unless ids.size.between?(1, 500)

        reply(200, players: ranks.among(board, ids))
      else reply(404, error: "not found")
      end
    rescue Invalid => error
      reply(422, error: error.message)
    rescue Unavailable => error
      warn error.message
      reply(503, error: "the ranks are away for a moment, points are safe")
    rescue PG::Error => error
      warn error.message
      reply(503, error: "not saved, please send it again")
    end

    private

    def parse(body)
      JSON.parse(body.to_s).then { it.is_a?(Hash) ? it : raise(Invalid, "an object, please") }
    rescue JSON::ParserError
      raise Invalid, "not JSON"
    end

    def number(text, range)
      Integer(text, 10).then { |it| range.cover?(it) ? it : raise(ArgumentError) }
    rescue ArgumentError
      raise Invalid, "a number from #{range.begin} to #{range.end}, please"
    end

    def reply(status, body) = [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(body) ] ]
  end
end
