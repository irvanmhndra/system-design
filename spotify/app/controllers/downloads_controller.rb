class DownloadsController < ApplicationController
  before_action :authenticate_listener!

  def create
    body = params.to_unsafe_h
    render json: { downloads: Offline.download(current_user, params[:device_id], body["track_ids"], body["quality"].presence || "normal") }
  end

  def check_in = render(json: Offline.check_in(current_user, params[:device_id]))

  def destroy
    Offline.remove(current_user, params[:device_id], Integer(params[:track_id], exception: false) || 0)
    head :no_content
  end

  # Signing a device out of downloads frees its place among the five.
  def destroy_all
    Offline.remove(current_user, params[:device_id])
    head :no_content
  end
end
