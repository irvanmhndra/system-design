class TweetsController < ApplicationController
  before_action :authenticate!, except: :index

  # GET /v1/users/:handle/tweets — the user timeline. No cache needed: it's one
  # indexed range scan on tweets(user_id, id).
  def index
    page = page_params
    scope = find_user.tweets.order(id: :desc).limit(page[:limit])
    scope = scope.where(id: ...page[:before]) if page[:before]
    ids = scope.pluck(:id)
    render_page(ids, ids.size == page[:limit] ? ids.last : nil)
  end

  def create
    tweet = Tweets::Post.call(user: current_user, body: params.require(:tweet).require(:body))
    render json: tweet.as_json, status: :created
  end

  # Only the author can delete. Other users' timelines still hold the id; it's
  # dropped when they read (see TweetList).
  def destroy
    tweet = current_user.tweets.find(params[:id]) # someone else's tweet -> 404, not 403: don't leak existence
    Tweet.transaction do
      tweet.destroy!
      User.update_counters(current_user.id, tweets_count: -1)
    end
    head :no_content
  end
end
