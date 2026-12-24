class TracksController < ApplicationController
  before_action :authenticate_listener!

  def show = render(json: track)

  # A link to the file to play now. The app asks for the next track's link
  # while this one plays, so the next one starts without a gap.
  def stream
    render json: Audio.link(Audio.pick(track, params[:quality].presence || "normal"))
  end

  private

  def track = Track.includes(:artist).find(Integer(params[:id], exception: false) || 0)
end
