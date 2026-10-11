# Turns tweet ids into JSON with a fixed number of queries, however long the
# list (no N+1): 1 for tweets + authors, 1 for "did I like these?".
module TweetList
  def self.render(ids, viewer:)
    tweets = Tweet.includes(:user).where(id: ids).index_by(&:id)
    liked = viewer ? Like.where(user: viewer, tweet_id: ids).pluck(:tweet_id).to_set : Set.new
    # Timelines may still hold ids of deleted tweets: skip them here
    # ("lazy deletion") instead of scrubbing millions of Redis lists.
    ids.filter_map { |id| tweets[id]&.as_json(liked: liked.include?(id)) }
  end
end
