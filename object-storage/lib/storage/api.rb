module Storage
  # PUT, GET, HEAD, DELETE /:bucket/*key                       GET with Range
  # GET    /:bucket?prefix=&delimiter=/&after=&limit=
  # POST   /:bucket/*key?uploads                                  begins an upload in parts
  # PUT    /:bucket/*key?upload=:id&part=3
  # POST   /:bucket/*key?upload=:id   [{"number": 1, "etag": "…"}]   makes it one object
  # DELETE /:bucket/*key?upload=:id
  class Api
    def initialize(gateway) = @gateway = gateway

    def call(env)
      query = Rack::Utils.parse_query(env["QUERY_STRING"])
      path = Rack::Utils.unescape_path(env["PATH_INFO"]).dup.force_encoding(Encoding::UTF_8)
      raise Invalid, "names are UTF-8" unless [ path, *query.values.compact ].all?(&:valid_encoding?) && !path.include?("\0")

      bucket, key = path.delete_prefix("/").split("/", 2)
      type = env["CONTENT_TYPE"] || "application/octet-stream"
      return list(bucket.to_s, query) if key.to_s.empty? && env["REQUEST_METHOD"] == "GET"

      key = key.to_s
      case [ env["REQUEST_METHOD"], query["upload"] ]
      in "PUT", nil then reply(200, { etag: @gateway.put(bucket.to_s, key, input(env), type:) })
      in "PUT", id then reply(200, { etag: @gateway.put_part(id, query["part"].to_i, input(env)) })
      in "GET", nil then download(bucket, key, env["HTTP_RANGE"])
      in "HEAD", nil then @gateway.head(bucket, key).then { [ 200, headers(it), [] ] }
      in "DELETE", nil
        @gateway.delete(bucket, key)
        [ 204, {}, [] ]
      in "DELETE", id
        @gateway.abort(id)
        [ 204, {}, [] ]
      in "POST", nil if query.key?("uploads") then reply(200, { upload: @gateway.start_upload(bucket.to_s, key, type:) })
      in "POST", String => id then reply(200, { etag: @gateway.complete(id, parts(env)) })
      else reply(405, { error: "not like this" })
      end
    rescue NotFound => error then reply(404, { error: error.message })
    rescue Invalid => error then reply(422, { error: error.message })
    rescue Unavailable, PG::Error => error
      warn error.message
      reply(503, { error: "try again in a moment" })
    end

    private

    def input(env) = env["rack.input"] || StringIO.new

    def parts(env)
      JSON.parse(input(env).read).map { [ Integer(it["number"]), it["etag"].to_s ] }
    rescue JSON::ParserError, TypeError, NoMethodError, ArgumentError
      raise Invalid, "a list of number and etag, please"
    end

    def list(bucket, query)
      limit = (query["limit"] || 1000).to_i.clamp(1, 1000)
      delimiter = query["delimiter"]
      raise Invalid, "the delimiter is one character" if delimiter && delimiter.length != 1

      reply(200, @gateway.list(bucket, prefix: query["prefix"].to_s, delimiter:, after: query["after"].to_s, limit:))
    end

    def headers(object) = { "content-type" => object.type, "content-length" => object.size.to_s, "etag" => %("#{object.etag}"), "accept-ranges" => "bytes" }

    def download(bucket, key, wanted)
      object = @gateway.head(bucket, key)
      ranges = Rack::Utils.get_byte_ranges(wanted, object.size)
      return [ 416, { "content-range" => "bytes */#{object.size}" }, [] ] if ranges == []

      range = ranges&.first if ranges&.size == 1
      headers = headers(object)
      headers.merge!("content-range" => "bytes #{range.begin}-#{range.end}/#{object.size}", "content-length" => range.size.to_s) if range
      # Asks for the first stripe before saying 200, so that a problem is still a 503.
      parts = @gateway.enum_for(:read, object, range:)
      parts.peek if object.size.positive?
      [ range ? 206 : 200, headers, parts ]
    end

    def reply(status, body) = [ status, { "content-type" => "application/json" }, [ JSON.generate(body) ] ]
  end
end
