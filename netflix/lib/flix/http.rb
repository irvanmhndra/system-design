require "net/http"
require "rack"
require "uri"

module Flix
  # Small helpers for the Rack apps and for asking each other over HTTP.
  module Http
    JSON_TYPE = { "content-type" => "application/json", "cache-control" => "no-store" }.freeze

    module_function

    def json(status, body, headers = {}) = [ status, JSON_TYPE.merge(headers), [ JSON.generate(body) ] ]

    # A POST body from our own pages and processes: JSON only, so another website can't
    # make a browser send one here with a plain form.
    def body(request)
      raise Refused.new("send_json", "send JSON") unless request.media_type == "application/json"

      parsed = JSON.parse(request.body.read(100_000).to_s)
      raise Refused.new("bad_request", "send a JSON object") unless parsed.is_a?(Hash)

      parsed
    rescue JSON::ParserError
      raise Refused.new("bad_request", "the body isn't JSON")
    end

    def get(url, timeout: 1.0) = request(Net::HTTP::Get.new(URI(url)), timeout:)

    def post(url, body, timeout: 1.0)
      request = Net::HTTP::Post.new(URI(url), "content-type" => "application/json")
      request.body = JSON.generate(body)
      request(request, timeout:)
    end

    # The parsed answer, or nil when there is none worth having.
    def request(request, timeout:)
      uri = request.uri
      response = Net::HTTP.start(uri.host, uri.port, open_timeout: [ timeout, 0.5 ].min, read_timeout: timeout, write_timeout: timeout, max_retries: 0) { |http| http.request(request) }
      return unless response.is_a?(Net::HTTPSuccess)

      response.content_type == "application/json" ? JSON.parse(response.body) : response.body
    rescue IOError, SystemCallError, Timeout::Error, Net::HTTPBadResponse, SocketError, JSON::ParserError
      nil
    end

    def serve(app, port, threads: 32)
      require "puma"
      require "puma/configuration"
      require "puma/launcher"
      Puma::Launcher.new(Puma::Configuration.new do |config|
        config.app app
        config.bind "tcp://127.0.0.1:#{port}"
        config.threads threads, threads
        config.quiet
      end).run
    end
  end
end
