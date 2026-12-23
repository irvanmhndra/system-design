require "rack"

module MiniKafka
  # A page to look at the cluster, and to send something.
  class Console
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze

    def initialize(addresses)
      @addresses = addresses
      @cluster = Cluster.new(addresses)
      @lines = {}
      @lock = Mutex.new
    end

    def call(env)
      request = Rack::Request.new(env)
      if request.get? && (name, type = FILES[request.path_info])
        return [ 200, { "content-type" => type, "cache-control" => "no-cache" }, [ File.read(File.join(PUBLIC, name)) ] ]
      end

      status, body = route(request)
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(body) ] ]
    rescue Refused, Producer::Failed, ArgumentError => e
      [ 422, { "content-type" => "application/json" }, [ JSON.generate({ "error" => e.message }) ] ]
    rescue *Connection::FAILURES
      [ 503, { "content-type" => "application/json" }, [ JSON.generate({ "error" => "No broker answers." }) ] ]
    end

    private

    def route(request)
      case [ request.request_method, request.path_info ]
      in [ "GET", "/up" ] then [ 200, {} ]
      in [ "GET", "/cluster" ] then [ 200, overview ]
      in [ "GET", "/messages" ] then [ 200, latest(request.params["topic"]) ]
      in [ "POST", "/messages" ]
        # Other websites can make a browser send a form here, but not JSON.
        return [ 415, { "error" => "send JSON" } ] unless request.media_type == "application/json"

        [ 201, send_one(request.body.read(100_000).to_s) ]
      else [ 404, { "error" => "not found" } ]
      end
    end

    def ask(broker, request)
      address = @cluster.address(broker)
      line = @lock.synchronize { @lines[address] ||= Line.new(*address, timeout: 1) }
      line.call(request)
    end

    # From everybody who answers. A frozen one is only missing.
    def overview
      metadata = @cluster.metadata(fresh: true)
      alive = metadata["brokers"].select { |_, one| one["alive"] }.keys
      found = alive.map do |id|
        Thread.new { [ id, ask(id, { "api" => "describe" })[0]["partitions"], ask(id, { "api" => "groups" })[0]["groups"] ] rescue nil }
      end.filter_map(&:value)
      copies = found.flat_map { |id, partitions, _| partitions.map { |one| [ [ one["topic"], one["partition"], id.to_i ], one ] } }.to_h
      topics = metadata["topics"].map do |name, topic|
        { "name" => name, "min_isr" => topic["min_isr"], "partitions" => topic["partitions"].each_with_index.map do |one, i|
          one.merge("ends" => one["replicas"].to_h { |id| [ id, copies.dig([ name, i, id ], "end") ] }, "committed" => copies.dig([ name, i, one["leader"] ], "committed"), "start" => copies.dig([ name, i, one["leader"] ], "start"))
        end }
      end
      { "brokers" => metadata["brokers"].sort_by { |id, _| id.to_i }.map { |id, one| { "id" => id.to_i, "port" => one["port"], "alive" => one["alive"], "leads" => topics.sum { |topic| topic["partitions"].count { |part| part["leader"] == id.to_i } } } },
        "topics" => topics, "groups" => found.flat_map(&:last) }
    end

    def latest(topic)
      partitions = @cluster.partitions(topic.to_s) or raise Refused, "unknown_topic"
      partitions.each_index.flat_map do |i|
        leader = @cluster.leader(topic, i)
        now = ask(leader, { "api" => "describe" })[0]["partitions"].find { |one| one.values_at("topic", "partition") == [ topic, i ] }
        from = [ now["committed"] - 10, now["start"] ].max
        answer, bytes = ask(leader, { "api" => "fetch", "wait_ms" => 0, "max_bytes" => 1 << 20, "partitions" => [ { "topic" => topic, "partition" => i, "offset" => from } ] })
        raise Refused, answer["partitions"][0]["error"] if answer["partitions"][0]["error"]

        records = []
        Batch.each(bytes) { |batch, info| Batch.records(batch, info).each_with_index { |(key, value), at| records << { "partition" => i, "offset" => info.base + at, "key" => show(key), "value" => show(value), "time" => info.time } } }
        records.last(10)
      end.sort_by { |record| [ -record["time"], -record["offset"] ] }.first(12)
    end

    def show(text) = text && text.scrub("?")[0, 200]

    def send_one(text)
      body = JSON.parse(text)
      raise ArgumentError, "send topic, key and value" unless body.is_a?(Hash) && body["topic"].is_a?(String) && body["value"].is_a?(String) && [ nil, "" ].include?(body["key"]) | body["key"].is_a?(String)

      producer = @lock.synchronize { @producer ||= Producer.new(@addresses, timeout: 8) }
      receipt = producer.send(body["topic"], body["value"], key: body["key"].to_s.empty? ? nil : body["key"])
      { "offset" => receipt.offset, "partition" => receipt.partition }
    rescue JSON::ParserError
      raise ArgumentError, "the body isn't JSON"
    end
  end
end
