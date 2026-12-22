# Marks unpaid orders and gives back their seats. Only tidying up: an expired
# hold already counts as free (Seat.free).
class ExpireOrdersJob
  include Sidekiq::Job
  sidekiq_options retry: false # the next run is the retry

  def perform = self.class.expire(Order.all)

  def self.expire(orders)
    orders.where(status: "pending").where("expires_at <= now()").find_each do |order|
      Order.transaction do
        expired = Order.where(id: order.id, status: "pending").where("expires_at <= now()").update_all("status = 'expired', updated_at = now()")
        order.release_seats! if expired == 1
      end
    end
  end
end
