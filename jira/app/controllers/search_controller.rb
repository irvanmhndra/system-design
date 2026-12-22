class SearchController < ApplicationController
  # GET /v1/search?jql=&limit=&cursor=
  def show
    result = Search.call(user: current_user, jql: params[:jql], limit: params[:limit], cursor: params[:cursor])
    render json: { issues: result.issues, next_cursor: result.next_cursor }
  end
end
