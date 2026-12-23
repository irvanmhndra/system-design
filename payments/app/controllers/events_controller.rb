# For merchants whose server was away for longer than we kept trying.
class EventsController < ApplicationController
  before_action :authenticate!

  def index = render(json: { events: page(merchant.events).map { |event| event.as_public.merge(delivery: event.delivery, attempts: event.attempts) } })
end
