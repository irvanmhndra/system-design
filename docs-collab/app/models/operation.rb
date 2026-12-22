class Operation < ApplicationRecord
  MAX_NOTIFY = 6000 # bytes. Postgres allows 8,000, and Action Cable adds its own

  belongs_to :document
  belongs_to :user

  def summary = { revision:, client_id:, seq:, user_id:, ops: }

  # Tell everyone who has the document open. A pasted chapter doesn't fit in a
  # NOTIFY, so then only the number goes out. Clients see they missed one and
  # fetch it, which they must be able to do anyway.
  def announce
    message = { type: "operation", **summary }
    message = { type: "operation", revision: } if message.to_json.bytesize > MAX_NOTIFY
    ActionCable.server.broadcast(document.stream, message)
  rescue StandardError => e
    # It's saved. Whoever missed the message catches up within seconds.
    Rails.logger.warn("Could not announce revision #{revision}: #{e.message}")
  end
end
