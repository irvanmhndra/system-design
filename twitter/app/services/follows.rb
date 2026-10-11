module Follows
  # Returns true if a new follow was created, false if it already existed.
  def self.follow(follower, followee)
    raise ApplicationController::ApiError.new("cannot_follow_self", "you can't follow yourself", :unprocessable_content) if follower == followee

    Follow.transaction do
      Follow.create!(follower:, followee:) # unique index = the real guard against double follows
      bump_counters(follower, followee, +1)
    end
    HomeTimeline.invalidate(follower.id) # their timeline must now include the new author
    true
  rescue ActiveRecord::RecordNotUnique
    false # already following: same result, so the endpoint is idempotent
  end

  def self.unfollow(follower, followee)
    removed = Follow.transaction do
      Follow.where(follower:, followee:).delete_all.tap { |n| bump_counters(follower, followee, -1) if n == 1 }
    end
    HomeTimeline.invalidate(follower.id) if removed == 1
    removed == 1
  end

  # Always update the two user rows in id order. If A follows B while B follows
  # A, both transactions lock the rows in the same order, so they can't
  # deadlock (lock A then wait for B / lock B then wait for A).
  def self.bump_counters(follower, followee, delta)
    [ [ follower.id, :following_count ], [ followee.id, :followers_count ] ].sort_by(&:first).each do |id, column|
      User.update_counters(id, column => delta)
    end
  end
end
