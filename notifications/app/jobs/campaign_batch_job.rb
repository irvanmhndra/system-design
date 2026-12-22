# Fans a campaign out, 1,000 people at a time. The new rows and the cursor
# commit together, so a crash at any point resumes exactly where it stopped:
# nobody is skipped, nobody gets it twice.
class CampaignBatchJob
  include Sidekiq::Job
  sidekiq_options queue: "default", retry: false # ResumeCampaignsJob picks it up

  BATCH = 1000

  def perform(id)
    more = Campaign.transaction do
      # SKIP LOCKED: someone else is on it already.
      campaign = Campaign.lock("FOR UPDATE SKIP LOCKED").find_by(id:, status: "running") or next false
      fan_out(campaign)
    end
    self.class.perform_async(id) if more
  end

  private

  def fan_out(campaign)
    user_ids = User.where("id > ?", campaign.cursor).order(:id).limit(BATCH).pluck(:id)
    if user_ids.empty?
      campaign.update!(status: "finished")
      return false
    end

    now = Time.current
    rows = user_ids.map { |user_id| { client_id: campaign.client_id, user_id:, template_id: campaign.template_id, campaign_id: campaign.id, data: campaign.data, created_at: now } }
    ids = Notification.insert_all!(rows, returning: :id).rows.flatten
    Delivery.insert_all!(ids.flat_map { |id| AcceptNotification.deliveries_for(id, campaign.template, due_at: now) })
    campaign.update!(cursor: user_ids.last, recipients: campaign.recipients + user_ids.size)
    true
  end
end
