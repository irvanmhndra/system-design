# The charge can't be inside a database transaction: it takes seconds, and it
# can't be rolled back. So three steps:
#   1. commit "paying": from here the seats can't expire;
#   2. call the gateway;
#   3. commit the result.
# If we die after 1, SettlePaymentsJob finds the order and asks the gateway.
module PayOrder
  def self.call(order, card:)
    return order if order.status == "paid" # a retry of a request that worked

    start(order)
    begin
      Gateway.charge(key: order.payment_key, amount_cents: order.total_cents, card:)
      finish(order, "succeeded")
    rescue Gateway::Declined
      finish(order, "declined")
      raise AppError.new("card_declined", "the card was declined, try another one", :unprocessable_content)
    rescue Gateway::Unknown
      # Say so, and let the job find out. Guessing "failed" would sell a paid
      # seat again; guessing "paid" would give it away.
      #
      # They can't choose more seats while this is open, and paying again needs no
      # turn. If they kept their place, a gateway that's down would fill the room
      # with people who wait, and stop the sale for everybody.
      WaitingRoom.leave(order.event_id, order.user_id)
    end
    order.reload
  end

  def self.start(order)
    Order.transaction do
      started = Order.where(id: order.id, status: "pending").where("expires_at > now()")
                     .update_all("status = 'paying', payment_attempt = payment_attempt + 1, updated_at = now()")
      refuse(order.reload) if started.zero?

      # Our clock may say "in time" while someone took a seat a moment ago. The
      # seats decide: if we can't lock in all of them, we don't charge.
      kept = Seat.where(order_id: order.id).update_all(held_until: nil)
      raise AppError.new("order_expired", "the time to pay is over", :conflict) if kept < order.quantity
    end
    order.reload
  end
  private_class_method :start

  def self.refuse(order)
    raise AppError.new("payment_running", "a payment for this order is running", :conflict) if order.status == "paying"

    raise AppError.new("order_expired", "the time to pay is over", :conflict)
  end
  private_class_method :refuse

  # Runs in the request, in the job, or in both at once. Only the first one
  # changes anything: the order must still be "paying" this same attempt.
  def self.finish(order, result)
    Order.transaction do
      mine = Order.where(id: order.id, status: "paying", payment_attempt: order.payment_attempt)
      if result == "succeeded"
        next if mine.update_all("status = 'paid', paid_at = now(), updated_at = now()").zero?

        Seat.where(order_id: order.id).update_all(status: "sold")
      else
        next if mine.update_all("status = 'pending', updated_at = now()").zero?

        # The clock goes on where it was. If the time is over, the seats are
        # free from this moment.
        Seat.where(order_id: order.id).update_all(held_until: order.expires_at)
      end
    end
    WaitingRoom.leave(order.event_id, order.user_id) if result == "succeeded"
  end
end
