require "net/http"
require "rack"

module KvStore
  # Calls between nodes: one POST each, over connections that are kept open.
  class HttpNetwork
    CONNECT_SECONDS = 0.3
    ANSWER_SECONDS = 1

    def initialize
      @idle = Hash.new { |hash, address| hash[address] = [] }
      @lock = Mutex.new
    end

    def call(from:, address:, op:, payload:)
      raise Unreachable, "unknown address" unless address

      response = send_to(address, from, op, payload)
      case response.code
      when "200" then JSON.parse(response.body).first
      when "400" then raise BadRequest, response.body
      when "409" then raise TooManySiblings, response.body
      else raise Unreachable, "#{address} answered #{response.code}"
      end
    end

    private

    def send_to(address, from, op, payload)
      if (http = @lock.synchronize { @idle[address].pop })
        begin
          return post(http, address, from, op, payload)
        rescue EOFError, Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNABORTED
          # The other side restarted, so all kept connections are dead. Try a new one.
          @lock.synchronize { @idle.delete(address) }
        end
      end
      post(connect(address), address, from, op, payload)
    rescue SystemCallError, IOError, Timeout::Error, Net::ProtocolError => e
      raise Unreachable, "#{address}: #{e.class}"
    end

    # A connection goes back to the others only after a complete answer. After a
    # timeout, the late answer would otherwise be read by the next call.
    def post(http, address, from, op, payload)
      complete = false
      response = http.post("/#{op}", JSON.generate(payload), "content-type" => "application/json", "x-node" => from)
      complete = true
      @lock.synchronize { @idle[address] << http }
      response
    ensure
      http.finish if !complete && http.started?
    end

    def connect(address)
      host, port = address.split(":")
      http = Net::HTTP.new(host, port.to_i, nil)
      http.open_timeout = CONNECT_SECONDS
      http.read_timeout = http.write_timeout = ANSWER_SECONDS
      http.max_retries = 0
      http.start
    end
  end

  # Answers the other nodes, on a port of its own. If clients used up all threads
  # of a shared port, nodes would wait for each other until everything times out.
  class PeerApp
    def initialize(node)
      @node = node
    end

    def call(env)
      request = Rack::Request.new(env)
      result = @node.receive(env["HTTP_X_NODE"], request.path_info.delete_prefix("/"), JSON.parse(request.body.read))
      reply(200, JSON.generate([ result ]))
    rescue BadRequest, JSON::ParserError => e then reply(400, e.message)
    rescue TooManySiblings => e then reply(409, e.message)
    rescue Unreachable => e then reply(503, e.message)
    end

    private

    def reply(status, body) = [ status, { "content-type" => "application/json" }, [ body ] ]
  end

  # The API for clients.
  class ClientApp
    MAX_BODY = 1024 * 1024
    MAX_KEY = 512

    def initialize(node, chaos: false)
      @node = node
      @chaos = chaos
    end

    def call(env)
      request = Rack::Request.new(env)
      case [ request.request_method, *request.path_info.split("/", 3).drop(1) ]
      in [ "GET", "kv", key ] then read(request, clean(key))
      in [ "PUT", "kv", key ] then write(request, clean(key))
      in [ "DELETE", "kv", key ] then delete(request, clean(key))
      in [ "GET", "owners", key ] then reply(200, owners(clean(key)))
      in [ "GET", "cluster" ] then reply(200, cluster)
      in [ "POST", "cluster", "leave" ] then @node.leave && reply(202, cluster)
      in [ "DELETE", "cluster", id ] then @node.remove(id) && reply(200, cluster)
      in [ "PUT", "chaos" ] if @chaos then block(request)
      else reply(404, "error" => "no such address")
      end
    rescue BadRequest, JSON::ParserError => e then reply(400, "error" => e.message)
    rescue TooManySiblings => e then reply(409, "error" => e.message)
    rescue NotEnoughReplicas => e then reply(503, "error" => e.message)
    end

    # What the client has seen, as text it just sends back with its next write.
    def self.pack(context) = [ JSON.generate(context) ].pack("m0").tr("+/", "-_").delete("=")

    def self.unpack(text)
      return {} if text.nil? || text == ""

      context = JSON.parse(text.tr("-_", "+/").unpack1("m"))
      valid = context.is_a?(Hash) && context.values.all? { |number| number.is_a?(Integer) && number > 0 }
      valid ? context : raise(BadRequest, "context is not valid")
    rescue JSON::ParserError, NoMethodError
      raise BadRequest, "context is not valid"
    end

    private

    def read(request, key)
      record = @node.coordinator.read(key, r: quorum(request, "r", @node.config.r), strict: strict?(request))
      # A deleted key has a context too. With it, a new value replaces the deletion.
      reply(record.values.empty? ? 404 : 200, "key" => key, "values" => record.values, "context" => self.class.pack(record.context))
    end

    def write(request, key)
      body = json(request)
      raise BadRequest, "value is missing" unless body.key?("value")

      saved(@node.coordinator.write(key, value: body["value"], context: self.class.unpack(body["context"]), **options(request)))
    end

    def delete(request, key)
      context = self.class.unpack(request.params["context"])
      raise BadRequest, "read the key first and send its context" if context.empty?

      saved(@node.coordinator.write(key, deleted: true, context:, **options(request)))
    end

    # The context may only be returned when there's just this one version. Otherwise
    # it would cover versions the client has never seen, and its next write would
    # silently replace them.
    def saved(record)
      alone = record.versions.size == 1
      reply(200, "versions" => record.versions.size, "context" => alone ? self.class.pack(record.context) : nil)
    end

    def options(request) = { w: quorum(request, "w", @node.config.w), strict: strict?(request) }
    def strict?(request) = request.params["strict"] == "true"

    def quorum(request, name, default)
      number = Integer(request.params.fetch(name, default), exception: false)
      number&.between?(1, @node.config.n) ? number : raise(BadRequest, "#{name} must be 1 to #{@node.config.n}")
    end

    def owners(key)
      partition = Position.partition(key)
      members = @node.membership
      { "key" => key, "partition" => partition, "owners" => members.owners(partition), "pending" => members.pending(partition),
        "next" => members.walk(partition) - members.owners(partition) }
    end

    def cluster
      members = @node.membership.table.to_h do |id, member|
        [ id, member.slice("address", "status").merge("alive" => @node.membership.alive?(id)) ]
      end
      { "node" => @node.id, "members" => members, "stats" => @node.stats }
    end

    # Pretend that the network to these nodes is broken, in both directions.
    def block(request)
      @node.blocked = Array(json(request)["blocked"])
      reply(200, "blocked" => @node.blocked)
    end

    def clean(key)
      key = Rack::Utils.unescape_path(key).force_encoding(Encoding::UTF_8)
      raise BadRequest, "a key is 1 to #{MAX_KEY} bytes of UTF-8" unless key.valid_encoding? && key.bytesize.between?(1, MAX_KEY)

      key
    end

    def json(request)
      text = request.body&.read(MAX_BODY + 1).to_s.force_encoding(Encoding::UTF_8)
      raise BadRequest, "the body may have #{MAX_BODY} bytes" if text.bytesize > MAX_BODY
      raise BadRequest, "the body is not UTF-8" unless text.valid_encoding?

      body = JSON.parse(text)
      body.is_a?(Hash) ? body : raise(BadRequest, "send a JSON object")
    end

    def reply(status, body) = [ status, { "content-type" => "application/json" }, [ JSON.generate(body) + "\n" ] ]
  end
end
