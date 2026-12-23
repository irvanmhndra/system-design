class HistoriesController < ApplicationController
  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { searches: History.matching(session_id, typed, limit) }
  end

  def destroy
    History.clear(session_id)
    head :no_content
  end
end
