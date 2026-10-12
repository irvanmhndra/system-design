module Reservations
  # pending ──confirm──▶ confirmed ──cancel──▶ cancelled
  #    │                                         ▲
  #    ├──────────────cancel─────────────────────┘
  #    └──(hold expires)──▶ expired
  #
  # Each step locks the reservation row first (SELECT ... FOR UPDATE), so a
  # payment confirmation racing the expiry job can't both win: whoever locks
  # second sees the new status. Rooms go back on sale in the same transaction.
  module Lifecycle
    Err = ApplicationController::ApiError

    module_function

    # Called when payment succeeds. Idempotent (payment webhooks repeat).
    def confirm!(reservation)
      reservation.with_lock do
        expire_now(reservation) if reservation.status == "pending" && reservation.expires_at <= Time.current
        reservation.update!(status: "confirmed", confirmed_at: Time.current, expires_at: nil) if reservation.status == "pending"
      end
      # Raise only AFTER the transaction: raising inside with_lock would roll
      # back the expiry above and keep the rooms held forever.
      refuse(reservation) unless reservation.status == "confirmed"
      reservation
    end

    def cancel!(reservation)
      reservation.with_lock do
        if reservation.status.in?(%w[pending confirmed])
          release(reservation)
          reservation.update!(status: "cancelled", cancelled_at: Time.current, expires_at: nil)
        end
      end
      refuse(reservation) unless reservation.status == "cancelled"
      reservation
    end

    # Used by ExpireReservationsJob (row already locked there).
    def expire_now(reservation)
      return unless reservation.status == "pending"

      release(reservation)
      reservation.update!(status: "expired", expires_at: nil)
    end

    def refuse(r) = raise(Err.new("reservation_#{r.status}", "reservation is #{r.status}", :conflict))

    def release(r) = RoomInventory.give_back!(r.room_type_id, r.check_in, r.check_out, r.rooms)
  end
end
