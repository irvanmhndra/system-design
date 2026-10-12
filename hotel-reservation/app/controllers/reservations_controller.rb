class ReservationsController < ApplicationController
  # POST /v1/reservations (Idempotency-Key header)
  # {room_type_id, check_in, check_out, rooms, guest: {name, email}}
  def create
    check_in, check_out = stay_dates
    guest = params.require(:guest)
    reservation, created = Reservations::Create.call(
      idempotency_key: request.headers["Idempotency-Key"], room_type_id: params.require(:room_type_id),
      check_in:, check_out:, rooms: params.fetch(:rooms, 1).to_i, guest_name: guest[:name], guest_email: guest[:email]
    )
    render json: reservation, status: created ? :created : :ok
  end

  def show = render(json: reservation)

  # In real life a payment provider's webhook calls this; here you call it.
  def confirm = render(json: Reservations::Lifecycle.confirm!(reservation))

  def cancel = render(json: Reservations::Lifecycle.cancel!(reservation))

  private

  def reservation = @reservation ||= Reservation.find(params[:id])
end
