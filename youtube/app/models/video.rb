class Video < ApplicationRecord
  VISIBILITIES = %w[public unlisted private].freeze

  belongs_to :user
  belongs_to :upload
  has_many :renditions, dependent: nil
  has_many :tasks, dependent: nil

  validates :title, presence: true, length: { maximum: 100 }
  validates :description, length: { maximum: 5000 }
  validates :visibility, inclusion: { in: VISIBILITIES }

  def owned_by?(user) = user && user_id == user.id

  # Watching needs a finished video. Private ones are for their owner only;
  # unlisted ones for anybody with the link.
  def watchable_by?(user) = state == "ready" && (visibility != "private" || owned_by?(user))

  # The owner also sees videos that are still processing, or failed.
  def visible_to?(user) = owned_by?(user) ? state != "deleted" : watchable_by?(user)

  # Someone else's private video is "not found", not "forbidden": the answer
  # mustn't tell that it exists.
  def self.find_visible!(id, user)
    video = find_by(id:)
    raise ActiveRecord::RecordNotFound unless video&.visible_to?(user)

    video
  end

  def self.find_owned!(id, user)
    video = user.videos.where.not(state: "deleted").find_by(id:)
    video or raise ActiveRecord::RecordNotFound
  end
end
