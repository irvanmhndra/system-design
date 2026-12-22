class Seat < ApplicationRecord
  belongs_to :event
  belongs_to :order, optional: true

  # An expired hold counts as free right here, in the query. The cleanup job can
  # be late, or dead, and nobody waits for a seat that isn't really taken.
  scope :free, -> { where("seats.status = 'available' OR (seats.status = 'held' AND seats.held_until <= now())") }

  def summary = { id:, section:, row:, number:, price_cents: }
end
