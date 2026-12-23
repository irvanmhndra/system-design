require "rack"

module Raft
  # The page: the nodes, their logs, and buttons to cut them off.
  class Console
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze

    def initialize(addresses)
      @text = addresses
      @addresses = addresses.split(",").map { |address| address.split(":").then { |host, port| [ host, port.to_i ] } }
      @ids = (1..@addresses.size).to_a
      @isolated = Set.new
      @lock = Mutex.new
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
      return [ 200, {} ] if request.get? && request.path_info == "/up"
      return [ 200, overview ] if request.get? && request.path_info == "/cluster"
      return [ 404, { "error" => "not found" } ] unless request.post?
      # Other websites can make a browser send a form here, but not JSON.
      return [ 415, { "error" => "send JSON" } ] unless request.media_type == "application/json"

      body = JSON.parse(request.body.read(100_000).to_s) rescue raise(ArgumentError, "the body isn't JSON")
      raise ArgumentError, "send a JSON object" unless body.is_a?(Hash)

      case request.path_info
      when "/isolate", "/join"
        node = body["node"]
        raise ArgumentError, "no such node" unless @ids.include?(node)

        @lock.synchronize { request.path_info == "/isolate" ? @isolated << node : @isolated.delete(node) }
        send_blocks
        [ 200, {} ]
      when "/heal"
        @lock.synchronize { @isolated.clear }
        send_blocks
        [ 200, {} ]
      when "/put"
        raise ArgumentError, "send key and value" unless body["key"].is_a?(String) && body["value"].is_a?(String)

        [ 200, client { |one| one.put(body["key"], body["value"]) } ]
      when "/get"
        raise ArgumentError, "send key" unless body["key"].is_a?(String)

        [ 200, { "value" => client { |one| one.get(body["key"]) } } ]
      else [ 404, { "error" => "not found" } ]
      end
    end

    def client
      one = Client.new(@text, timeout: 3)
      yield one
    ensure
      one&.close
    end

    def ask(id, request)
      connection = Connection.new(*@addresses[id - 1], timeout: 0.4)
      connection.call(request)
    rescue Refused, *Connection::FAILURES
      nil
    ensure
      connection&.close
    end

    # Who should not hear whom. Sent again whenever a node forgot it, after a restart.
    def blocked(id)
      isolated = @lock.synchronize { @isolated.dup }
      (isolated.include?(id) ? @ids - [ id ] : isolated.to_a).sort
    end

    # At once, so nothing slips through before the next look.
    def send_blocks = @ids.map { |id| Thread.new { ask(id, { "api" => "block", "peers" => blocked(id) }) } }.each(&:join)

    def overview
      nodes = @ids.map { |id| Thread.new { ask(id, { "api" => "status" }) || { "id" => id, "down" => true } } }.map(&:value)
      nodes.each { |one| ask(one["id"], { "api" => "block", "peers" => blocked(one["id"]) }) if !one["down"] && one["blocked"] != blocked(one["id"]) }
      { "nodes" => nodes, "isolated" => @lock.synchronize { @isolated.to_a } }
    end
  end
end
