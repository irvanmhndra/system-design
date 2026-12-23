require "rails_helper"

RSpec.describe "Notifications" do
  def create(template, headers: {}, **params) = api_post("/v1/notifications", { user_id: ana.id, template: template.key, **params }, headers:)

  it "accepts first and sends later, on every channel of the template" do
    create(shipped, data: { order: 42 })
    expect(response).to have_http_status(:accepted)
    expect(json["deliveries"].pluck("channel", "status")).to eq([ %w[email pending], %w[push pending] ])
    expect(messages).to be_empty

    run_jobs
    api_get "/v1/notifications/#{json["id"]}"
    expect(json["deliveries"].pluck("status")).to eq(%w[sent sent])
    expect(messages.pluck(:recipient, :subject)).to contain_exactly([ "ana@example.com", "Order 42" ], [ "ana-phone", "Order 42" ])
  end

  it "sends once for a repeated Idempotency-Key" do
    headers = { "Idempotency-Key" => "order-42" }
    create(shipped, data: { order: 42 }, headers:)
    id = json["id"]
    create(shipped, data: { order: 42 }, headers:)
    expect(response).to have_http_status(:ok)
    expect(json["id"]).to eq(id)
    create(shipped, data: { order: 43 }, headers:)
    expect([ response.status, error_code ]).to eq([ 409, "idempotency_key_reused" ])
  end

  it "accepts one of 5 identical requests arriving at once" do
    ids = [ shop, ana, shipped ]
    results = race(5) { AcceptNotification.call(client: ids[0], user_id: ids[1].id, template_key: "shipped", data: { "order" => 1 }, idempotency_key: "k") }
    expect(results.grep(Exception)).to eq([])
    expect(results.count(&:last)).to eq(1)
    expect(Delivery.count).to eq(2)
  end

  it "keeps the notification when Redis is down, and sends it when it's back" do
    allow(DispatchJob).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)
    create(shipped, data: { order: 1 })
    expect(response).to have_http_status(:accepted)
    tick
    expect(messages.count).to eq(2)
  end

  it "waits for send_at" do
    create(shipped, data: { order: 1 }, send_at: 2.hours.from_now.iso8601)
    run_jobs
    expect(messages).to be_empty
    travel_to(3.hours.from_now) { tick }
    expect(messages.count).to eq(2)
  end

  it "refuses requests that could never be sent" do
    create(shipped)
    expect([ response.status, error_code ]).to eq([ 422, "missing_data" ])
    create(shipped, data: "x")
    expect([ response.status, error_code ]).to eq([ 422, "invalid_body" ])
    create(shipped, data: { order: 1 }, send_at: "tomorrow")
    expect([ response.status, error_code ]).to eq([ 422, "invalid_send_at" ])
    api_post "/v1/notifications", { user_id: { a: 1 }, template: "nope" }
    expect(response).to have_http_status(:not_found)
  end

  it "needs an API key, and hides other clients' notifications" do
    post "/v1/notifications", params: {}, as: :json
    expect(response).to have_http_status(:unauthorized)

    id = notify(login_code, data: { "code" => "1" }).notification_id
    Client.create!(name: "other", api_key_digest: Client.digest("key-other"))
    get "/v1/notifications/#{id}", headers: auth("key-other")
    expect(response).to have_http_status(:not_found)
  end

  describe "preferences" do
    it "are on by default, and security isn't in the list" do
      api_put "/v1/users/#{ana.id}/preferences", { category: "marketing", channel: "email", enabled: false }
      api_get "/v1/users/#{ana.id}/preferences"
      expect(json["preferences"].size).to eq(6)
      expect(json["preferences"].reject { |p| p["enabled"] }).to eq([ { "category" => "marketing", "channel" => "email", "enabled" => false } ])

      api_put "/v1/users/#{ana.id}/preferences", { category: "security", channel: "sms", enabled: false }
      expect([ response.status, error_code ]).to eq([ 422, "invalid_preference" ])
    end
  end

  describe "campaigns" do
    before { User.insert_all!((1..7).map { |n| { name: "u#{n}", email: "u#{n}@example.com" } }) }

    it "reaches everyone exactly once, batch by batch" do
      stub_const("CampaignBatchJob::BATCH", 3)
      api_post "/v1/campaigns", { template: sale.key }
      expect(response).to have_http_status(:accepted)
      run_jobs
      tick
      api_get "/v1/campaigns/#{json["id"]}"
      expect(json).to include("status" => "finished", "recipients" => 7, "deliveries" => { "sent" => 7 })
      expect(messages.pluck(:recipient).uniq.size).to eq(7)
    end

    it "continues where a crashed worker stopped" do
      stub_const("CampaignBatchJob::BATCH", 3)
      campaign = Campaign.create!(client: shop, template: sale)
      allow(CampaignBatchJob).to receive(:perform_async) # the worker dies: the next batch never gets queued
      CampaignBatchJob.new.perform(campaign.id)
      expect(campaign.reload).to have_attributes(recipients: 3, status: "running")

      allow(CampaignBatchJob).to receive(:perform_async).and_call_original
      travel_to(2.minutes.from_now) { ResumeCampaignsJob.new.perform && run_jobs }
      expect(campaign.reload).to have_attributes(recipients: 7, status: "finished")
      expect(campaign.notifications.distinct.count(:user_id)).to eq(7)
    end

    it "never doubles anyone, even with several workers on it" do
      stub_const("CampaignBatchJob::BATCH", 2)
      campaign = Campaign.create!(client: shop, template: sale)
      results = race(4) { 4.times { CampaignBatchJob.new.perform(campaign.id) } }
      expect(results.grep(Exception)).to eq([])
      expect(campaign.notifications.count).to eq(campaign.reload.recipients)
      expect(campaign.notifications.distinct.count(:user_id)).to eq(campaign.recipients)
    end

    it "is for marketing only" do
      api_post "/v1/campaigns", { template: shipped.key }
      expect([ response.status, error_code ]).to eq([ 422, "not_marketing" ])
    end
  end

  it "refuses text that Postgres can't take" do
    api_post "/v1/notifications", { user_id: ana.id, template: shipped.key, data: { order: "1\0" } }
    expect([ response.status, error_code ]).to eq([ 422, "invalid_body" ])
  end

  describe "delivery receipts" do
    let!(:delivery) { notify(shipped, data: { "order" => 1 }).tap { run_jobs } }

    def receipt(event, reference: delivery.id, at: Time.current.to_i, signature: nil)
      body = { reference:, event: }.to_json
      post "/v1/receipts/mailpost", params: body, headers: { "Content-Type" => "application/json", "X-Timestamp" => at.to_s,
                                                              "X-Signature" => signature || ReceiptsController.sign(at, body) }
    end

    it "marks the delivery, and ignores repeats and unknown ids" do
      receipt("delivered")
      expect(response).to have_http_status(:no_content)
      expect(delivery.reload.status).to eq("delivered")
      receipt("bounced")
      expect(delivery.reload.status).to eq("delivered")
      receipt("delivered", reference: "nope")
      expect(response).to have_http_status(:no_content)
      receipt("opened")
      expect(error_code).to eq("invalid_event")
    end

    it "rejects forged and old ones" do
      receipt("bounced", signature: "0" * 64)
      expect(response).to have_http_status(:unauthorized)
      receipt("bounced", at: 10.minutes.ago.to_i)
      expect(response).to have_http_status(:unauthorized)
      expect(delivery.reload.status).to eq("sent")
    end
  end
end
