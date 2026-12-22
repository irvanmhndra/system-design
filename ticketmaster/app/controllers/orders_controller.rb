class OrdersController < ApplicationController
  # Either {"seat_ids": [1, 2]} or {"section": "A", "quantity": 2}.
  def create
    event = Event.find(params[:event_id])
    raise AppError.new("not_your_turn", "wait for your turn in the line", :forbidden) unless WaitingRoom.inside?(event, current_user)

    render json: hold(event).summary, status: :created
  end

  def index = render(json: { orders: mine.includes(:seats).order(created_at: :desc).limit(50).map(&:summary) })
  def show = render(json: mine.find(params[:id]).summary)

  # 202 while we don't know yet whether the payment went through: ask again.
  def pay
    card = params[:card]
    raise AppError.new("invalid_body", "card must be a token", :unprocessable_content) unless card.is_a?(String) && card.start_with?("tok_")

    order = PayOrder.call(mine.find(params[:id]), card:)
    render json: order.summary, status: order.status == "paid" ? :ok : :accepted
  end

  def cancel
    order = mine.find(params[:id])
    Order.transaction do
      cancelled = Order.where(id: order.id, status: "pending").update_all(status: "cancelled", updated_at: Time.current)
      raise AppError.new("not_open", "only an unpaid order can be cancelled", :conflict) if cancelled.zero?

      order.release_seats!
    end
    head :no_content
  end

  private

  def mine = Order.where(user: current_user)

  def hold(event)
    ids, section, quantity = params.values_at(:seat_ids, :section, :quantity)
    if ids.is_a?(Array) && ids.all?(Integer)
      HoldSeats.exact(event:, user: current_user, seat_ids: ids)
    elsif section.is_a?(String) && quantity.is_a?(Integer)
      HoldSeats.best(event:, user: current_user, section:, quantity:)
    else
      raise AppError.new("invalid_body", "send seat_ids, or section and quantity", :unprocessable_content)
    end
  end
end
