# pending -> paying -> paid
#    ^         |
#    \---------+  declined: try another card
# pending -> expired, cancelled
class Order < ApplicationRecord
  HOLD_FOR = 8.minutes
  OPEN = %w[pending paying].freeze

  belongs_to :event
  belongs_to :user
  has_many :seats, -> { order(:section, :row, :number) }, inverse_of: :order

  def summary
    { id:, event_id:, status:, quantity:, total_cents:, expires_at:, paid_at:, seats: seats.map(&:summary) }
  end

  # Each attempt gets its own key: a second card is a new charge, a repeated
  # request for the same attempt isn't.
  def payment_key = "order-#{id}-#{payment_attempt}"

  # Give the seats back, if they're still ours: after expiring, someone else
  # may already hold them.
  def release_seats!
    Seat.where(order_id: id).update_all(status: "available", order_id: nil, held_until: nil)
  end
end
