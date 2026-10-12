class Reservation < ApplicationRecord
  HOLD_FOR = 15.minutes # time to pay before the rooms go back on sale

  belongs_to :room_type

  validates :guest_name, :guest_email, presence: true
  validates :rooms, numericality: { only_integer: true, in: 1..10 }
  validate :sane_dates

  def nights = (check_out - check_in).to_i
  def active? = status.in?(%w[pending confirmed])

  def as_json(*)
    { id:, room_type_id:, guest_name:, guest_email:, check_in:, check_out:, nights:, rooms:, total_price:,
      status:, expires_at: expires_at&.iso8601, confirmed_at: confirmed_at&.iso8601, cancelled_at: cancelled_at&.iso8601 }
  end

  private

  def sane_dates
    return errors.add(:check_out, "must be after check-in") unless check_in && check_out && check_out > check_in

    errors.add(:check_in, "can't be in the past") if check_in < Date.current
    errors.add(:base, "stays are limited to 30 nights") if nights > 30
  end
end
