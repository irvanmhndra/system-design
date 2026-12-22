class EventsController < ApplicationController
  skip_before_action :authenticate!

  def index = render(json: { events: Event.order(:on_sale_at, :id).limit(100).map(&:summary) })
  def show = render(json: Event.find(params[:id]).summary)
  def seats = render(json: SeatMap.json(Event.find(params[:id])))
end
