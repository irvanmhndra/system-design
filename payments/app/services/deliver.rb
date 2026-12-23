require "net/http"

# Sends events to the merchants' servers. "At least once": when the answer to a
# delivery is lost, it is sent again, so receivers look at the id. The order isn't
# promised either; "version" in the payload tells which one is newer.
module Deliver
  module_function

  def work_one
    event = Event.transaction do
      due = Event.where(delivery: "pending").where(next_attempt_at: ..Time.current)
      due.order(:next_attempt_at).lock("FOR UPDATE SKIP LOCKED").first&.tap do |row|
        Event.where(id: row.id).update_all([ "attempts = attempts + 1, next_attempt_at = ?", Time.current + Pay.settings.webhook_timeout * 3 + 5 ])
      end
    end
    event && deliver(event.reload)
  end

  def deliver(event)
    error = send_to(event.merchant, JSON.generate(event.as_public))
    return event.update!(delivery: "delivered", last_error: nil) unless error

    dead = event.attempts >= Pay.settings.webhook_attempts
    event.update!(delivery: dead ? "dead" : "pending", last_error: error.to_s[0, 200],
                  next_attempt_at: Time.current + Pay.backoff(Pay.settings.webhook_retry_seconds, event.attempts))
  end

  # Returns what went wrong, or nil.
  def send_to(merchant, body)
    return "no address" unless merchant.webhook_url

    uri = SafeAddress.parse(merchant.webhook_url)
    request = Net::HTTP::Post.new(uri, "Content-Type" => "application/json", "User-Agent" => "payments-webhooks", "Pay-Signature" => Signature.sign(merchant.webhook_secret, body))
    request.body = body
    http = Net::HTTP.new(uri.hostname, uri.port, nil) # nil: no proxy from the environment
    http.ipaddr = SafeAddress.resolve(uri)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = http.read_timeout = http.write_timeout = Pay.settings.webhook_timeout
    http.max_retries = 0
    # Only the status: the body is theirs and can be endless. Redirects aren't followed.
    status = nil
    Timeout.timeout(Pay.settings.webhook_timeout * 2) { http.start { http.request(request) { |response| (status = response.code.to_i) && break } } }
    status.between?(200, 299) ? nil : "HTTP #{status}"
  rescue SafeAddress::Refused, *ProviderClient::FAILURES => e
    "#{e.class}: #{e.message}"
  end
end
