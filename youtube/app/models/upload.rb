class Upload < ApplicationRecord
  belongs_to :user
  has_one :video, dependent: nil

  def part_path = Media.path("uploads", "#{id}.part")
  def source_path = Media.path("sources", "#{id}.bin")

  # Uploads nobody finished take disk space; they go after a day.
  def self.expire!
    where(state: "uploading").where(expires_at: ...Time.current).find_each do |upload|
      # The last byte may arrive right now: under the lock, look again.
      expired = upload.with_lock { upload.state == "uploading" && upload.update!(state: "expired") }
      FileUtils.rm_f(upload.part_path) if expired
    end
  end
end
