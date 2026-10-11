module Tweets
  module Post
    # Tweet row, counter and fan-out job commit in ONE transaction (Solid Queue
    # stores jobs in this database). Either everything happens or nothing does:
    # no tweet that is never fanned out, no job for a tweet that rolled back.
    def self.call(user:, body:)
      Tweet.transaction do
        tweet = user.tweets.create!(body:)
        User.update_counters(user.id, tweets_count: 1) # atomic "SET n = n + 1": no lost updates
        FanOutTweetJob.perform_later(tweet.id)
        tweet
      end
    end
  end
end
