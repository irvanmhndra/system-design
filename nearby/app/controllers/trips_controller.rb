class TripsController < ApplicationController
  before_action(only: %i[create cancel]) { authenticate!("rider") }
  before_action(only: %i[accept decline start complete]) { authenticate!("driver") }
  before_action(only: :show) { authenticate! }

  def create
    trip, created = Trips.request(person, place(params[:pickup], "pickup"), place(params[:dropoff], "dropoff"))
    render json: trip_json(trip), status: created ? :created : :ok
  end

  def show = render(json: trip_json(Trip.find_by!(id: params[:id], "#{person.role}_id": person.id)))
  def cancel = render(json: trip_json(Trips.cancel(params[:id], person)))
  def accept = render(json: trip_json(Trips.accept(params[:id], person)))
  def start = render(json: trip_json(Trips.start(params[:id], person)))
  def complete = render(json: trip_json(Trips.complete(params[:id], person)))

  def decline
    Trips.decline(params[:id], person)
    head :no_content # it isn't theirs any more
  end
end
