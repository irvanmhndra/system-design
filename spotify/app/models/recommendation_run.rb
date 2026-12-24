class RecommendationRun < ApplicationRecord
  self.primary_key = :week

  # The week listeners see: the newest one whose build finished.
  def self.published = where(status: "done").order(week: :desc).first
end
