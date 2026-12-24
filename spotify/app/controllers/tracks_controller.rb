class TracksController < ApplicationController
  before_action :authenticate_listener!

  def show
    render json: Track.includes(:artist).find(Integer(params[:id], exception: false) || 0)
  end
end
