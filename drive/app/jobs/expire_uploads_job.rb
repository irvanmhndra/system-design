# Uploads that were started and never finished.
class ExpireUploadsJob
  include Sidekiq::Job
  sidekiq_options queue: "low", retry: 3

  def perform
    Upload.where(status: "pending", expires_at: ..Time.current).find_each do |upload|
      upload.with_lock { upload.update!(status: "expired") unless upload.completed? }
      ObjectStore.delete_prefix(upload.staging_prefix)
    end
  end
end
