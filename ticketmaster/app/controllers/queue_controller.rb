class QueueController < ApplicationController
  def join = render_answer(WaitingRoom.join(event, current_user))

  def show
    answer = WaitingRoom.look(event, current_user)
    raise AppError.new("not_in_line", "join the line first", :not_found) if answer.status == "outside"

    render_answer(answer)
  end

  private

  def event = @event ||= Event.find(params[:event_id])

  # The server says when to ask again: far back in the line, that's rarely.
  # 100,000 people polling every second would be a second stampede.
  def render_answer(answer)
    ask_again_in = answer.place && (event.on_sale? ? (answer.place / event.shoppers).clamp(2, 60) : 30)
    render json: { status: answer.status, place: answer.place, ends_at: answer.ends_at, ask_again_in: }
  end
end
