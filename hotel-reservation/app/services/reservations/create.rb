module Reservations
  # Book rooms. The reservation starts as `pending` and holds its rooms for
  # Reservation::HOLD_FOR while the guest pays; ExpireReservationsJob puts the
  # rooms back on sale if they never do.
  module Create
    Err = ApplicationController::ApiError

    # Returns [reservation, created?]
    def self.call(idempotency_key:, room_type_id:, check_in:, check_out:, rooms:, guest_name:, guest_email:)
      raise Err.new("idempotency_key_required", "Idempotency-Key header is required", :unprocessable_content) if idempotency_key.blank?

      # A retry (double click, flaky network) returns the first result.
      replay = lambda do
        existing = Reservation.find_by(idempotency_key:) or next
        same = existing.room_type_id == room_type_id.to_i && existing.check_in == check_in && existing.check_out == check_out && existing.rooms == rooms
        raise Err.new("idempotency_key_reused", "this Idempotency-Key was used for a different booking", :conflict) unless same

        [ existing, false ]
      end
      first = replay.call and return first

      room_type = RoomType.find(room_type_id)
      reservation = Reservation.new(room_type:, check_in:, check_out:, rooms:, guest_name:, guest_email:, idempotency_key:,
                                    status: "pending", expires_at: Reservation::HOLD_FOR.from_now)
      reservation.validate!
      # Price is locked now: later price changes don't affect this booking.
      reservation.total_price = room_type.price_per_night * reservation.nights * rooms

      Reservation.transaction do
        RoomInventory.take!(room_type.id, check_in, check_out, rooms)
        reservation.save!
      end
      [ reservation, true ]
    rescue ActiveRecord::RecordNotUnique
      replay.call # the same request, sent twice at once: the other one won
    rescue RoomInventory::SoldOut
      # Perhaps to ourselves: the other half of a double click may have taken the last room.
      replay.call || raise(Err.new("sold_out", "not enough rooms for every night of this stay", :conflict))
    end
  end
end
