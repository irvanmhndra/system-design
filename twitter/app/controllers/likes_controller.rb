class LikesController < ApplicationController
  before_action :authenticate!

  def create
    Likes.like(current_user, tweet)
    render json: tweet.reload.as_json(liked: true)
  end

  def destroy
    Likes.unlike(current_user, tweet)
    render json: tweet.reload.as_json(liked: false)
  end

  private

  def tweet = @tweet ||= Tweet.find(params[:id])
end
