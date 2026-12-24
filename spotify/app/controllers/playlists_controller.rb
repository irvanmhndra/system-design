class PlaylistsController < ApplicationController
  before_action :authenticate_listener!

  def index = render(json: { playlists: playlists.mine.map(&:as_json) })

  def create = render(json: playlists.create(body), status: :created)

  def show
    playlist, items = playlists.items(params[:id], offset: params[:offset], limit: params[:limit])
    render json: playlist.as_json.merge(items: items.map(&:as_json))
  end

  def update = render(json: playlists.update(params[:id], body))

  def destroy
    playlists.destroy(params[:id])
    head :no_content
  end

  private

  def playlists = Playlists.new(current_user)
  def body = params.to_unsafe_h.slice("name", "collaborative", "public")
end
