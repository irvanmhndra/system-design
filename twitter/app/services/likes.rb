module Likes
  def self.like(user, tweet)
    Like.transaction do
      Like.create!(user:, tweet:)
      Tweet.update_counters(tweet.id, likes_count: 1)
    end
    true
  rescue ActiveRecord::RecordNotUnique
    false # double tap: the unique index makes it a no-op
  end

  def self.unlike(user, tweet)
    Like.transaction do
      (Like.where(user:, tweet:).delete_all == 1).tap { |removed| Tweet.update_counters(tweet.id, likes_count: -1) if removed }
    end
  end
end
