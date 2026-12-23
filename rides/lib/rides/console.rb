require "rack"

module Rides
  # The page: the cities with their shards and drivers, the trips as workflows with
  # their histories, the workers and the wallet.
  class Console
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze

    def initialize(engine, shards, wallet)
      @engine = Rides.address(engine)
      @shards = Rides.shard_addresses(shards)
      @wallet = Rides.address(wallet)
      @random = Random.new
      @maps = CITIES.keys.map { |name| map(name) }
    end

    def call(env)
      request = Rack::Request.new(env)
      if request.get? && (name, type = FILES[request.path_info])
        return [ 200, { "content-type" => type, "cache-control" => "no-cache" }, [ File.read(File.join(PUBLIC, name)) ] ]
      end

      status, body = route(request)
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(body) ] ]
    rescue Refused, ArgumentError => e
      [ 422, { "content-type" => "application/json" }, [ JSON.generate({ "error" => e.message }) ] ]
    end

    private

    def route(request)
      return [ 200, state ] if request.get? && request.path_info == "/state"
      return [ 200, @maps ] if request.get? && request.path_info == "/maps"
      return [ 200, ask(@engine, { "api" => "describe", "id" => request.params["id"].to_s }, raise: true) ] if request.get? && request.path_info == "/flow"
      return [ 404, { "error" => "not found" } ] unless request.post?
      # Other websites can make a browser send a form here, but not JSON.
      return [ 415, { "error" => "send JSON" } ] unless request.media_type == "application/json"

      body = JSON.parse(request.body.read(10_000).to_s) rescue raise(ArgumentError, "the body isn't JSON")
      raise ArgumentError, "send a JSON object" unless body.is_a?(Hash)

      case request.path_info
      when "/ride" then [ 200, ride(body["city"]) ]
      when "/kill" then [ 200, ask(@engine, { "api" => "kill_worker", "worker" => body["worker"].to_s }, raise: true) ]
      else [ 404, { "error" => "not found" } ]
      end
    end

    def ride(city)
      raise ArgumentError, "a city is one of #{CITIES.keys.join(', ')}" unless CITIES.key?(city)

      id = "page-#{Time.now.strftime('%H%M%S')}-#{SecureRandom.hex(2)}"
      input = { "from" => Map.place(city, @random), "to" => Map.place(city, @random), "rider" => "rider-page", "city" => city }
      ask(@engine, { "api" => "start", "id" => id, "type" => "trip", "input" => input }, raise: true)
    end

    def ask(address, request, raise: false)
      connection = Connection.new(*address, timeout: 0.5)
      connection.call(request)
    rescue *Connection::FAILURES
      raise ArgumentError, "the engine doesn't answer" if raise
    rescue Refused => e
      raise if raise

      { "error" => e.message }
    ensure
      connection&.close
    end

    def state
      shards = @shards.map { |name, address| [ name, Thread.new { ask(address, { "api" => "status" }) } ] }
      wallet = Thread.new { ask(@wallet, { "api" => "ledger" }) }
      engine = ask(@engine, { "api" => "overview" })
      {
        "engine" => engine,
        "wallet" => wallet.value,
        "shards" => shards.map do |name, thread|
          status = thread.value
          next { "name" => name, "up" => false } unless status

          drivers = status["drivers"].map { |driver| Hex.xy(driver["lat"], driver["lng"]).map { |v| v.round(2) } + [ driver["state"], driver["id"] ] }
          { "name" => name, "up" => true, "drivers" => drivers, "homes" => status["homes"], "offers" => status["offers"] }
        end
      }
    end

    # A city's big hexagons, coloured by shard, in kilometres.
    def map(name)
      cells = Map.cells(name).map { |cell| { "shard" => Map.shard_of_cell(cell), "points" => Hex.corners_xy(cell).map { |point| point.map { |v| v.round(2) } } } }
      xs, ys = cells.flat_map { |cell| cell["points"] }.transpose
      { "city" => name, "cells" => cells, "box" => [ xs.min, ys.min, xs.max - xs.min, ys.max - ys.min ].map { |v| v.round(2) } }
    end
  end
end
