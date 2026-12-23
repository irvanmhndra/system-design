require "net/http"

# Talks to the payment provider. There are three answers, not two: yes, no, and
# "we don't know". A timeout isn't a no: the money may have moved, and only the
# answer got lost.
module ProviderClient
  Result = Data.define(:outcome, :ref, :code) # outcome: :succeeded, :failed, :unknown

  FAILURES = [ SystemCallError, SocketError, Timeout::Error, EOFError, IOError, Net::ProtocolError, Net::HTTPBadResponse, OpenSSL::SSL::SSLError, JSON::ParserError ].freeze

  module_function

  # The operation's uid is the idempotency key, so this may be sent again and again.
  def perform(operation)
    payment = operation.payment
    response = request(Net::HTTP::Post, "/v1/operations", {
      key: operation.uid, kind: operation.kind, amount: operation.amount, currency: operation.currency,
      source: payment&.source, original: payment&.provider_ref
    })
    read(response)
  rescue *FAILURES => e
    unknown(e.class.name)
  end

  def reports = JSON.parse(request!("/v1/settlements"))["reports"]
  def report(uid) = JSON.parse(request!("/v1/settlements/#{uid}"))

  def read(response)
    case response.code.to_i
    when 200
      body = JSON.parse(response.body)
      case body["status"]
      when "succeeded" then Result.new(outcome: :succeeded, ref: body.fetch("id"), code: nil)
      when "declined" then Result.new(outcome: :failed, ref: body.fetch("id"), code: body["code"] || "declined")
      else unknown("status #{body['status'].inspect}")
      end
    when 422 then Result.new(outcome: :failed, ref: nil, code: "rejected") # it was read, and refused
    else unknown("HTTP #{response.code}") # also 401 and 429: those say nothing about the money
    end
  end

  def unknown(why) = Result.new(outcome: :unknown, ref: nil, code: why)

  def request!(path)
    response = request(Net::HTTP::Get, path)
    raise IOError, "#{path}: HTTP #{response.code}" unless response.code == "200"

    response.body
  end

  def request(verb, path, body = nil)
    uri = URI.join(Pay.settings.provider_url, path)
    message = verb.new(uri, "Authorization" => "Bearer #{Pay.settings.provider_secret}", "Content-Type" => "application/json")
    message.body = JSON.generate(body) if body
    timeout = Pay.settings.provider_timeout
    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: timeout, read_timeout: timeout, write_timeout: timeout, max_retries: 0) do |http|
      http.request(message)
    end
  end
end
