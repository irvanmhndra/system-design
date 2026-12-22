# Sends through email, SMS and push providers. These are fakes with the
# behaviour that matters: they can be down, time out, reject an address, and
# they ignore a repeated idempotency key like the real ones do.
module Providers
  # In order of preference. The second is used while the first is down.
  FOR = { "email" => %w[mailpost sendly], "sms" => %w[textly smsgate], "push" => %w[pushhub] }.freeze
  PER_SECOND = { "mailpost" => 100, "sendly" => 50, "textly" => 20, "smsgate" => 10, "pushhub" => 500 }.freeze
  TIMEOUT = 10 # seconds

  # Three kinds of failure, because each needs a different answer:
  class Rejected < StandardError; end    # "no such number": never try again
  class Unavailable < StandardError; end # it surely wasn't accepted: try again, anywhere
  class Unknown < StandardError; end     # no answer: maybe it was. Try again, but at the SAME provider

  # Returns the provider's message id.
  def self.deliver(provider, to:, subject:, body:, idempotency_key:)
    mode = Sidekiq.redis { |redis| redis.call("GET", "fake:#{provider}") }
    raise Unavailable, "503 from #{provider}" if mode == "down"
    raise Rejected, "invalid recipient" if to.include?("invalid")

    FakeProviderMessage.insert_all([ { provider:, idempotency_key:, recipient: to, subject:, body:, created_at: Time.current } ],
                                   unique_by: [ :provider, :idempotency_key ])
    raise Unknown, "timeout from #{provider}" if mode == "timeout" # it did arrive, but we'll never hear

    "#{provider}-#{idempotency_key}"
  end

  # Break a fake provider: "down", "timeout", or nil to fix it.
  def self.fake(provider, mode)
    Sidekiq.redis { |redis| mode ? redis.call("SET", "fake:#{provider}", mode) : redis.call("DEL", "fake:#{provider}") }
  end
end
