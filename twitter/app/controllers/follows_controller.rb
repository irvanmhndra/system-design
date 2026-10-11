class FollowsController < ApplicationController
  before_action :authenticate!

  # PUT-like semantics on POST/DELETE: repeating either is harmless.
  def create
    Follows.follow(current_user, find_user)
    render json: { following: true }
  end

  def destroy
    Follows.unfollow(current_user, find_user)
    render json: { following: false }
  end
end
