class ResumeCampaignsJob
  include Sidekiq::Job
  sidekiq_options queue: "default", retry: false

  def perform
    Campaign.where(status: "running", updated_at: ..1.minute.ago).ids.each { |id| CampaignBatchJob.perform_async(id) }
  end
end
