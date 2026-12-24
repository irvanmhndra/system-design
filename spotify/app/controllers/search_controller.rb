class SearchController < ApplicationController
  before_action :authenticate_listener!

  def show = render(json: Search.call(params[:q], limit: params[:limit]))
end
