# The payment company. A fake with the parts that make payments hard: it can
# decline, and it can take the money without us ever hearing about it.
module Gateway
  class Declined < StandardError; end
  class Unknown < StandardError; end # no answer. Maybe it charged, maybe not

  def self.charge(key:, amount_cents:, card:)
    raise Unknown, "connection lost before it arrived" if card == "tok_lost"

    status = card == "tok_declined" ? "declined" : "succeeded"
    FakeCharge.insert_all([ { idempotency_key: key, amount_cents:, status:, created_at: Time.current } ], unique_by: :idempotency_key)
    raise Unknown, "timeout" if card == "tok_timeout"
    raise Declined unless FakeCharge.find_by!(idempotency_key: key).status == "succeeded"
  end

  # What happened to this charge? If the gateway has never seen it, it's voided,
  # so that a request still on its way can't charge the card after we've given
  # the seats away. "Not found" alone wouldn't be a safe answer.
  def self.settle(key)
    FakeCharge.insert_all([ { idempotency_key: key, amount_cents: 0, status: "voided", created_at: Time.current } ], unique_by: :idempotency_key)
    FakeCharge.find_by!(idempotency_key: key).status
  end
end
