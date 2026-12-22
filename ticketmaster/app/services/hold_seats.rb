# Takes seats for a few minutes: all of them or none.
module HoldSeats
  TRIES = 5

  # These exact seats.
  def self.exact(event:, user:, seat_ids:)
    ids = seat_ids.uniq
    check_quantity!(event, ids.size)
    hold(event, user, ids) or raise AppError.new("seats_taken", "someone else has one of these seats", :conflict)
  end

  # "Two together in section A." Everyone asking for the best seats wants the
  # same ones, so pick at random among the first few places that fit, and try
  # again if somebody was faster.
  def self.best(event:, user:, section:, quantity:)
    check_quantity!(event, quantity)
    TRIES.times do
      places = together(event, section, quantity)
      raise AppError.new("sold_out", "no #{quantity} seats together in section #{section}", :conflict) if places.empty?

      order = hold(event, user, places.first(20).sample)
      return order if order
    end
    raise AppError.new("seats_taken", "too busy, please try again", :conflict)
  end

  # Returns the order, or nil if any seat was gone.
  def self.hold(event, user, ids)
    expire_old_order(event, user)
    Order.transaction do
      order = Order.create!(event:, user:, quantity: ids.size, expires_at: Order::HOLD_FOR.from_now)
      check_limit!(event, user)

      # SKIP LOCKED: a seat someone is taking this very moment counts as gone.
      # Nobody waits, so nobody can deadlock either (me A then B, you B then A).
      free = Seat.free.where(event_id: event.id, id: ids).lock("FOR UPDATE SKIP LOCKED").to_a
      raise ActiveRecord::Rollback if free.size < ids.size

      Seat.where(id: ids).update_all(status: "held", order_id: order.id, held_until: order.expires_at)
      order.update!(total_cents: free.sum(&:price_cents))
      order
    end
  rescue ActiveRecord::RecordNotUnique
    raise AppError.new("order_open", "you already have an open order for this event: pay or cancel it", :conflict)
  end
  private_class_method :hold

  # After inserting our own order, not before. The unique index made us wait for
  # any other order of this user that was just being paid, so now we see it.
  def self.check_limit!(event, user)
    total = Order.where(event:, user:, status: [ *Order::OPEN, "paid" ]).sum(:quantity)
    return if total <= event.max_per_user

    raise AppError.new("limit_reached", "at most #{event.max_per_user} tickets per person", :unprocessable_content)
  end
  private_class_method :check_limit!

  def self.check_quantity!(event, quantity)
    return if quantity.between?(1, event.max_per_user)

    raise AppError.new("limit_reached", "choose 1 to #{event.max_per_user} seats", :unprocessable_content)
  end
  private_class_method :check_quantity!

  # Every run of `quantity` free neighbours, front rows first.
  def self.together(event, section, quantity)
    seats = Seat.free.where(event_id: event.id, section:).order(:row, :number).pluck(:id, :row, :number)
    seats.each_cons(quantity).filter_map do |run|
      run.map(&:first) if run.first[1] == run.last[1] && run.last[2] - run.first[2] == quantity - 1
    end
  end
  private_class_method :together

  # Don't make someone wait for the cleanup job to be able to order again.
  def self.expire_old_order(event, user)
    ExpireOrdersJob.expire(Order.where(event:, user:))
  end
  private_class_method :expire_old_order
end
