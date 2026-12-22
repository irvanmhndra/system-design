class CampaignsController < ApplicationController
  def create
    template = Template.find_by!(key: params[:template].to_s)
    raise AppError.new("not_marketing", "campaigns need a marketing template", :unprocessable_content) unless template.category == "marketing"

    template.check!(template_data)
    campaign = Campaign.create!(client: current_client, template:, data: template_data)
    begin
      CampaignBatchJob.perform_async(campaign.id)
    rescue RedisClient::Error
      # ResumeCampaignsJob starts it
    end
    render json: summary(campaign), status: :accepted
  end

  def show = render(json: summary(Campaign.find_by!(id: params[:id], client: current_client)))

  private

  def summary(campaign)
    deliveries = Delivery.joins(:notification).where(notifications: { campaign_id: campaign.id }).group(:status).count
    { id: campaign.id, template: campaign.template.key, status: campaign.status, recipients: campaign.recipients, deliveries: }
  end
end
