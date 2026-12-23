require "rack"

module Transactions
  # The page: every account, every lock and promise, and the coordinator's state.
  class Console
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze

    def initialize(coordinator, shards)
      @coordinator = coordinator
      @shards = shards.split(",").map { |address| Transactions.address(address) }
    end

    def call(env)
      request = Rack::Request.new(env)
      if request.get? && (name, type = FILES[request.path_info])
        return [ 200, { "content-type" => type, "cache-control" => "no-cache" }, [ File.read(File.join(PUBLIC, name)) ] ]
      end

      status, body = route(request)
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(body) ] ]
    rescue Refused, Client::Unknown, ArgumentError => e
      [ 422, { "content-type" => "application/json" }, [ JSON.generate({ "error" => e.message }) ] ]
    end

    private

    def route(request)
      return [ 200, state ] if request.get? && request.path_info == "/state"
      return [ 404, { "error" => "not found" } ] unless request.post?
      # Other websites can make a browser send a form here, but not JSON.
      return [ 415, { "error" => "send JSON" } ] unless request.media_type == "application/json"

      body = JSON.parse(request.body.read(100_000).to_s) rescue raise(ArgumentError, "the body isn't JSON")
      raise ArgumentError, "send a JSON object" unless body.is_a?(Hash)

      case request.path_info
      when "/transfer" then [ 200, client { |one| one.transfer(*body.values_at("mode", "from", "to", "amount")) } ]
      when "/audit" then [ 200, client(&:audit) ]
      when "/failpoint" then [ 200, ask(Transactions.address(@coordinator), { "api" => "failpoint", "at" => body["at"] }, raise: true) ]
      else [ 404, { "error" => "not found" } ]
      end
    end

    def client
      one = Client.new(@coordinator, timeout: 6)
      yield one
    ensure
      one&.close
    end

    def ask(address, request, raise: false)
      connection = Connection.new(*address, timeout: 0.5)
      connection.call(request)
    rescue *Connection::FAILURES
      raise ArgumentError, "the coordinator doesn't answer" if raise
    ensure
      connection&.close
    end

    def state
      shards = @shards.map { |address| Thread.new { ask(address, { "api" => "status" }) } }
      coordinator = ask(Transactions.address(@coordinator), { "api" => "overview" })
      { "coordinator" => coordinator, "shards" => shards.map(&:value) }
    end
  end
end
