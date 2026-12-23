module Exchange
  # HTTP. Everything is checked here, before it gets into the journal: what is
  # written there will be carried out at every start.
  class Api
    class Problem < StandardError
      attr_reader :status, :code

      def initialize(status, code, message)
        super(message)
        @status = status
        @code = code
      end
    end

    STATUS = { "not_found" => 404, "conflict" => 409 }.freeze # everything else that the engine refuses is 422
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze

    def initialize(sequencer) = @sequencer = sequencer

    def call(env)
      method, path = env.values_at("REQUEST_METHOD", "PATH_INFO")
      status, body = route(method, path, env)
      return [ status, body[0], [ body[1] ] ] if body.is_a?(Array) # a file

      answer(status, body)
    rescue Problem => e
      answer(e.status, { "error" => { "code" => e.code, "message" => e.message } })
    rescue Sequencer::Full
      answer(503, { "error" => { "code" => "busy", "message" => "too many are waiting; nothing was done" } }, "retry-after" => "1")
    rescue Sequencer::Unknown
      answer(504, { "error" => { "code" => "unknown", "message" => "no answer in time; ask again with the same client_id" } })
    end

    private

    def answer(status, body, headers = {})
      [ status, { "content-type" => "application/json", "cache-control" => "no-store", **headers }, [ JSON.generate(body) ] ]
    end

    def route(method, path, env)
      case [ method, path ]
      in [ "GET", "/up" ] then [ 200, { "ok" => true } ]
      in [ "GET", "/" | "/app.js" | "/app.css" ]
        name, type = FILES[path]
        [ 200, [ { "content-type" => type, "cache-control" => "no-cache" }, File.read(File.join(PUBLIC, name)) ] ]
      in [ "GET", %r{\A/v1/market/([A-Z]{1,10})\z} ] then [ 200, market(path[11..]) ]
      in [ "GET", "/v1/symbols" ] then [ 200, SYMBOLS ]
      in [ "POST", "/v1/accounts" ] then open_account(json(env))
      in [ "GET", "/v1/account" ]
        id = account(env)
        [ 200, @sequencer.read { |engine| engine.show_account(id) } ]
      in [ "POST", "/v1/orders" ] then result(201, @sequencer.submit(place(account(env), json(env))))
      in [ "GET", %r{\A/v1/orders/\d{1,15}\z} ]
        id = account(env)
        result(200, @sequencer.read { |engine| engine.show_own_order(id, path[11..].to_i) })
      in [ "DELETE", %r{\A/v1/orders/\d{1,15}\z} ]
        result(200, @sequencer.submit({ "do" => "cancel", "account" => account(env), "order" => path[11..].to_i }))
      else raise Problem.new(404, "not_found", "not found")
      end
    end

    def result(status, outcome)
      return [ outcome["repeated"] ? 200 : status, outcome ] unless (error = outcome["error"])

      raise Problem.new(STATUS.fetch(error["code"], 422), error["code"], error["message"])
    end

    def market(symbol) = @sequencer.market(symbol) || raise(Problem.new(404, "not_found", "no such share"))

    # The journal is kept forever and gets the token's digest, not the token.
    def open_account(body)
      name = body["name"]
      invalid!("name must be text of 1 to 40 characters") unless name.is_a?(String) && name.strip.length.between?(1, 40)
      token = "tk_#{SecureRandom.hex(20)}"
      account = @sequencer.submit({ "do" => "open", "name" => name.strip, "digest" => Digest::SHA256.hexdigest(token) })
      [ 201, account.merge("token" => token) ]
    end

    def account(env)
      token = env["HTTP_AUTHORIZATION"].to_s.scrub[/\ABearer (tk_\h{40})\z/, 1]
      # Looked up beside the engine's thread: one read of a Hash that only grows.
      token && @sequencer.engine.account_id(Digest::SHA256.hexdigest(token)) or raise Problem.new(401, "unauthorized", "missing or invalid token")
    end

    def place(account, body)
      symbol, side, kind, price, quantity, client_id = body.values_at("symbol", "side", "kind", "price", "quantity", "client_id")
      kind ||= "limit"
      invalid!("symbol must be one of #{SYMBOLS.join(', ')}") unless SYMBOLS.include?(symbol)
      invalid!("side must be buy or sell") unless %w[buy sell].include?(side)
      invalid!("kind must be limit, market, ioc, fok or post") unless %w[limit market ioc fok post].include?(kind)
      invalid!("quantity must be a whole number from 1 to #{MAX_QUANTITY}") unless quantity.is_a?(Integer) && quantity.between?(1, MAX_QUANTITY)
      if kind == "market"
        invalid!("a market order has no price") unless price.nil?
      else
        invalid!("price must be a whole number from 1 to #{MAX_PRICE}") unless price.is_a?(Integer) && price.between?(1, MAX_PRICE)
      end
      invalid!("client_id must be 1 to 60 letters, digits, - or _") unless client_id.nil? || (client_id.is_a?(String) && client_id.match?(/\A[\w-]{1,60}\z/))
      { "do" => "place", "account" => account, "symbol" => symbol, "side" => side, "kind" => kind, "price" => price, "quantity" => quantity, "client_id" => client_id }
    end

    def json(env)
      text = env["rack.input"]&.read(10_001).to_s.dup.force_encoding("UTF-8")
      raise Problem.new(413, "invalid", "too long") if text.bytesize > 10_000

      body = JSON.parse(text)
      raise Problem.new(400, "invalid", "send a JSON object") unless body.is_a?(Hash)

      body
    rescue JSON::ParserError, EncodingError
      raise Problem.new(400, "invalid", "the body isn't JSON")
    end

    def invalid!(message) = raise(Problem.new(422, "invalid", message))
  end
end
