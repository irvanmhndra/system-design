# Fan-out on write: copy a new tweet's id into the home timelines of the
# author's followers. Runs at-least-once (retries may repeat a push), which is
# fine because HomeTimeline#page de-duplicates.
#
# At real scale one job per tweet is too coarse: you'd enqueue one job per
# batch of followers so millions of pushes spread over many workers.
class FanOutTweetJob < ApplicationJob
  BATCH = 1_000

  def perform(tweet_id)
    tweet = Tweet.find_by(id: tweet_id) or return # deleted before we got to it
    author = tweet.user

    HomeTimeline.push([ author.id ], tweet.id) # you see your own tweets
    return if author.celebrity? # followers pull it at read time instead

    Follow.where(followee_id: author.id).in_batches(of: BATCH) do |batch|
      HomeTimeline.push(batch.pluck(:follower_id), tweet.id)
    end
  end
end
