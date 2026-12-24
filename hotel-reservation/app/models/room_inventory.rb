class RoomInventory < ApplicationRecord
  class SoldOut < StandardError; end

  self.primary_key = %i[room_type_id date]
  belongs_to :room_type

  # Opens nights for sale. Idempotent (existing nights are left alone), so a
  # daily job can keep a rolling window open.
  def self.open!(room_type, from:, to:)
    rows = (from...to).map { |date| { room_type_id: room_type.id, date:, total: room_type.total_rooms, reserved: 0 } }
    insert_all(rows, unique_by: %i[room_type_id date]) if rows.any?
  end

  # The heart of the system: take `rooms` for every night in [check_in, check_out)
  # in ONE conditional UPDATE. Postgres locks each row it updates, so two
  # bookings for the last room are serialized: the second sees reserved = total,
  # its WHERE no longer matches, and it updates fewer rows than nights.
  #
  # Compare the race-prone version: SELECT availability, then UPDATE. Two
  # requests both read "1 left" and both book it.
  def self.take!(room_type_id, check_in, check_out, rooms)
    nights = (check_out - check_in).to_i
    lock_nights(room_type_id, check_in, check_out)
    updated = where(room_type_id:, date: check_in...check_out)
      .where("reserved + :rooms <= total", rooms:)
      .update_all([ "reserved = reserved + ?", rooms ])
    # Some night was full or not on sale. Raising rolls back the caller's
    # transaction, which also undoes the nights we did take.
    raise SoldOut unless updated == nights
  end

  def self.give_back!(room_type_id, check_in, check_out, rooms)
    lock_nights(room_type_id, check_in, check_out)
    where(room_type_id:, date: check_in...check_out).update_all([ "reserved = reserved - ?", rooms ])
  end

  # An UPDATE locks rows in the order it happens to read them. With real
  # statistics that is often the order they lie on disk (a seq or bitmap scan),
  # and every update moves a row. Two bookings of the same week could then each
  # hold a night the other one wants: a deadlock. Locking by date first gives
  # every transaction the same order.
  def self.lock_nights(room_type_id, check_in, check_out)
    where(room_type_id:, date: check_in...check_out).order(:date).lock.pluck(:date)
  end
  private_class_method :lock_nights
end
