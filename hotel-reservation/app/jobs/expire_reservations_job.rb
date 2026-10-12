# Every minute: put rooms from unpaid, expired holds back on sale.
# SKIP LOCKED lets several workers run this without blocking each other or
# expiring the same reservation twice.
class ExpireReservationsJob < ApplicationJob
  def perform
    loop do
      expired = Reservation.transaction do
        batch = Reservation.where(status: "pending").where(expires_at: ..Time.current)
                           .order(:expires_at).limit(100).lock("FOR UPDATE SKIP LOCKED").to_a
        batch.each { Reservations::Lifecycle.expire_now(it) }
        batch.size
      end
      break if expired < 100
    end
  end
end
