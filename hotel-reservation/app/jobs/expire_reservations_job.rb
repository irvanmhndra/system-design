# Every minute: put rooms from unpaid, expired holds back on sale.
# SKIP LOCKED lets several workers run this without blocking each other or
# expiring the same reservation twice.
#
# One reservation per transaction. A batch would hold the nights of one stay while
# asking for those of another, in any order; a guest booking across both then holds
# what the job wants and wants what the job holds: a deadlock.
class ExpireReservationsJob < ApplicationJob
  def perform
    loop do
      expired = Reservation.transaction do
        Reservation.where(status: "pending").where(expires_at: ..Time.current)
                   .order(:expires_at).lock("FOR UPDATE SKIP LOCKED").first
                   &.tap { Reservations::Lifecycle.expire_now(it) }
      end
      break unless expired
    end
  end
end
