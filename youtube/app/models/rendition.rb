class Rendition < ApplicationRecord
  belongs_to :video
  has_many :segments, dependent: nil

  AUDIO_CODEC = "mp4a.40.2".freeze

  scope :ready, -> { where(state: "ready") }
  scope :pictures, -> { where(kind: "video") }

  def dir = File.join(Media.video_dir(video_id), name)
  def segment_path(index) = File.join(dir, format("seg_%05d.ts", index))
end
