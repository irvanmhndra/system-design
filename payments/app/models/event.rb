# A message for the merchant, stored in the transaction of the change it is
# about (an outbox). Sending it right there would tell of changes that are then
# rolled back, or lose the message when the process dies after the commit.
class Event < ApplicationRecord
  belongs_to :merchant

  def self.emit(merchant, kind, object)
    create!(uid: Pay.uid("evt"), merchant:, kind:, payload: object.as_public,
            delivery: merchant.webhook_url ? "pending" : "none", next_attempt_at: Time.current)
  end

  def as_public = { id: uid, type: kind, created_at: created_at.iso8601(3), data: payload }
end
