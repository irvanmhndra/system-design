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
      if (existing = Reservation.find_by(idempotency_key:))
        same = existing.room_type_id == room_type_id.to_i && existing.check_in == check_in && existing.check_out == check_out && existing.rooms == rooms
        raise Err.new("idempotency_key_reused", "this Idempotency-Key was used for a different booking", :conflict) unless same

        return [ existing, false ]
      end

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
    rescue RoomInventory::SoldOut
      raise Err.new("sold_out", "not enough rooms for every night of this stay", :conflict)
    rescue ActiveRecord::RecordNotUnique
      [ Reservation.find_by!(idempotency_key:), false ] # a concurrent retry with the same key won
    end
  end
end
