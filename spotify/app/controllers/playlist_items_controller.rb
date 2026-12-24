class PlaylistItemsController < ApplicationController
  before_action :authenticate_listener!

  def create
    item = playlists.add(params[:id], track_id: body["track_id"], **place)
    render json: item_with_version(item), status: :created
  end

  def update = render(json: item_with_version(playlists.move(params[:id], item_id, **place)))

  def destroy
    playlists.remove(params[:id], item_id)
    head :no_content
  end

  def add_collaborator
    playlists.add_collaborator(params[:id], body["user_id"])
    head :no_content
  end

  def remove_collaborator
    playlists.remove_collaborator(params[:id], Integer(params[:user_id], exception: false) || 0)
    head :no_content
  end

  private

  def playlists = Playlists.new(current_user)
  def body = params.to_unsafe_h
  def item_id = Integer(params[:item_id], exception: false) || 0

  def place
    { before: body["before"], after: body["after"] }.each_value do |id|
      raise AppError.new("invalid", "before and after are item ids", :unprocessable_entity) unless id.nil? || id.is_a?(Integer)
    end
  end

  def item_with_version(item) = item.as_json.merge(version: item.playlist.reload.version)
end
