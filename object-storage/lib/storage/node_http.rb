module Storage
  # A node behind HTTP, and the other end of it. NodeClient has the methods of Node, so
  # the gateway can't tell whether a node is in the same process.
  #
  # PUT, GET /shards/:id    POST /delete, /check  (ids, 16 bytes each)    GET /stats
  # POST /compact
  class NodeServer
    def initialize(node) = @node = node

    def call(env)
      body = -> { env["rack.input"]&.read.to_s.b }
      case [ env["REQUEST_METHOD"], env["PATH_INFO"] ]
      in "PUT", %r{\A/shards/(\h{32})\z}
        id = [ $1 ].pack("H*")
        data = body.()
        return reply(400, "cut off on the way") unless Zlib.crc32(data).to_s == env["HTTP_X_CRC32"]

        @node.put(id, data)
        reply(200)
      in "GET", %r{\A/shards/(\h{32})\z} then reply(200, @node.get([ $1 ].pack("H*")))
      in "POST", "/delete" then reply(200, @node.delete(ids(body.())).to_s && "")
      in "POST", "/check" then reply(200, @node.check(ids(body.())).join)
      in "POST", "/compact" then reply(200, @node.compact.to_s)
      in "GET", "/stats" then reply(200, JSON.generate(@node.stats))
      else reply(404)
      end
    rescue NotFound then reply(404)
    rescue Invalid then reply(409)
    rescue Corrupt => error
      warn error.message
      reply(410)
    end

    private

    def ids(body) = body.unpack("a16" * (body.bytesize / 16))
    def reply(status, body = "") = [ status, { "content-type" => "application/octet-stream" }, [ body ] ]
  end

  class NodeClient
    attr_reader :name

    def initialize(name, port, timeout: 5)
      @name, @port, @timeout = name, port, timeout
      @free = Queue.new
    end

    def put(id, data) = ask(:Put, "/shards/#{id.unpack1("H*")}", data, "x-crc32" => Zlib.crc32(data).to_s) && nil
    def get(id) = ask(:Get, "/shards/#{id.unpack1("H*")}")
    def delete(ids) = ask(:Post, "/delete", ids.join) && nil
    def check(ids) = ask(:Post, "/check", ids.join).then { it.unpack("a16" * (it.bytesize / 16)) }
    def compact = ask(:Post, "/compact", "").to_i
    def stats = JSON.parse(ask(:Get, "/stats"), symbolize_names: true)

    private

    def ask(verb, path, body = nil, headers = {})
      request = Net::HTTP.const_get(verb).new(path, headers)
      request.body = body if body
      answer = with { |http| http.request(request) }
      case answer.code
      when "200" then answer.body.to_s.b
      when "404" then raise NotFound, "#{name} doesn't have it"
      when "409" then raise Invalid, "deleted before"
      when "410" then raise Corrupt, "#{name} has it broken"
      else raise Unavailable, "#{name}: #{answer.code}"
      end
    end

    def with
      http = begin
        @free.pop(true)
      rescue ThreadError
        Net::HTTP.new("127.0.0.1", @port).tap do |it|
          it.open_timeout, it.read_timeout, it.write_timeout, it.max_retries = 1, @timeout, @timeout, 0
          it.start
        end
      end
      answer = yield http
      @free << http
      answer
    rescue SystemCallError, IOError, Timeout::Error, Net::ProtocolError => error
      http&.finish if http&.started?
      raise Unavailable, "#{name}: #{error.class}"
    end
  end
end
