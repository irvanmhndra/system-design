# Sends one delivery. No Sidekiq retries: the row knows when it's due again.
#
# A job can run twice (a slow worker whose lease ran out, a doubled push), so:
# - claiming is one UPDATE that only succeeds on a queued row;
# - every later write says "if this is still my claim" (claims only goes up, a
#   fencing token), so a worker that wakes up late can't overwrite newer results;
# - the provider gets the delivery id as idempotency key.
class DeliverJob
  include Sidekiq::Job
  sidekiq_options retry: false

  def perform(id)
    @delivery = claim(id) or return

    answer = Policy.check(@delivery)
    case answer.action
    when :skip then finish(status: "skipped", reason: answer.reason)
    when :defer then postpone(answer.until, answer.reason)
    else send_it
    end
  end

  private

  def claim(id)
    claimed = Delivery.where(id:, status: "queued")
                      .update_all([ "status = 'sending', claims = claims + 1, leased_until = ?", Delivery::SEND_LEASE.from_now ])
    Delivery.includes(notification: [ :user, :template ]).find(id) if claimed == 1
  end

  def send_it
    provider = pick_provider or return postpone(Breaker::OPEN_FOR.seconds.from_now, "no provider available")
    wait = Throttle.wait_for(provider, per_second: Providers::PER_SECOND.fetch(provider))
    return postpone((wait + rand).seconds.from_now, "throttled") if wait.positive?

    # Written down before the call. If we die during it, the next attempt knows
    # whom to ask again. And if it isn't ours any more (we stood still for longer
    # than the lease), someone else has sent it, maybe through another provider.
    call(provider) if mine.update_all(provider:) == 1
  end

  # After an unanswered call only the same provider will do: its idempotency key
  # stops a second message, another provider would happily send one.
  def pick_provider
    candidates = @delivery.provider ? [ @delivery.provider ] : Providers::FOR.fetch(@delivery.channel)
    candidates.find { |provider| Breaker.allow?(provider) }
  end

  def call(provider)
    subject, body = @delivery.notification.template.render(@delivery.notification.data)
    message_id = Providers.deliver(provider, to: @delivery.notification.user.address(@delivery.channel),
                                             subject:, body:, idempotency_key: @delivery.id)
    Breaker.succeeded(provider)
    finish(status: "sent", provider_message_id: message_id, sent_at: Time.current, reason: nil)
  rescue Providers::Rejected => e
    Breaker.succeeded(provider) # it works fine, the address doesn't
    finish(status: "bounced", reason: e.message)
  rescue Providers::Unavailable => e
    Breaker.failed(provider)
    # This try didn't arrive. An earlier one without an answer may have, and
    # @delivery.provider still says so: then no other provider may send it.
    retry_later(e, provider: @delivery.provider)
  rescue Providers::Unknown => e
    Breaker.failed(provider)
    retry_later(e, provider:)
  end

  def retry_later(error, provider:)
    failures = @delivery.failures + 1
    return finish(status: "dead", failures:, reason: error.message, provider:) if failures >= Delivery::MAX_FAILURES

    finish(status: "pending", failures:, due_at: Delivery.backoff(failures).from_now, reason: error.message, provider:)
  end

  def postpone(due_at, reason) = finish(status: "pending", due_at:, reason:)

  def finish(**changes) = mine.update_all(leased_until: nil, updated_at: Time.current, **changes)
  def mine = Delivery.where(id: @delivery.id, status: "sending", claims: @delivery.claims)
end
