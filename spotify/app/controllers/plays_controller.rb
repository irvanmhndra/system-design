class PlaysController < ApplicationController
  before_action :authenticate_listener!

  # The app's queue of plays, sent when online. 200 with what happened to each:
  # a duplicate is not an error, it's the answer to a retry.
  def create
    result = PlayIngest.call(current_user, params.to_unsafe_h["plays"])
    render json: { accepted: result.accepted, duplicates: result.duplicates, rejected: result.rejected }
  end
end
