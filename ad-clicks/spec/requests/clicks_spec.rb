require "rails_helper"

RSpec.describe "POST /v1/clicks", type: :request do
  def send_clicks(*clicks) = post("/v1/clicks", params: { clicks: clicks.flatten }, as: :json)
  def statuses = json["results"].map { |result| result["status"] }

  before { at(ClickHelpers::START + 5000) }

  it "puts clicks on the log, and only once" do
    first = click
    send_clicks(first, click)
    expect(response).to have_http_status(:accepted)
    expect(json.slice("accepted", "duplicates")).to eq("accepted" => 2, "duplicates" => 0)

    send_clicks(first, first) # a retry, and the same click twice in one request
    expect(statuses).to eq(%w[duplicate duplicate])
    expect(Array.new(8) { |p| Pipeline.redis.call("XLEN", Pipeline.stream(p)) }.sum).to eq(2)
  end

  it "takes clicks while Postgres is down: the list of ads just gets older" do
    known = click
    send_clicks(known)
    AdDirectory.expire!
    allow(Ad).to receive(:pluck).and_raise(ActiveRecord::ConnectionNotEstablished)
    send_clicks(click)
    expect(response).to have_http_status(:accepted)
    expect(statuses).to eq(%w[accepted])
  end

  it "says what's wrong with each click, and keeps the good ones" do
    send_clicks(
      click, { "click_id" => "nope" }, "not a click", click.merge("ad_id" => 999_999), click.merge("ad_id" => ad(1, owner: "Other").id),
      click.merge("occurred_at" => "yesterday"), click.merge("country" => "id"), click(at: ClickHelpers::START - 8 * 86_400_000),
      click.merge("ad_id" => ad.id.to_s), click.except("country")
    )
    expect(statuses).to eq(%w[accepted invalid invalid unknown_ad accepted invalid invalid too_old accepted accepted])
    expect(json["results"][2]["click_id"]).to be_nil
  end

  it "uses the server's time for clicks from the future" do
    send_clicks(click(at: ClickHelpers::START + 3_600_000))
    drain(aggregators)
    expect(counts.keys.map { |key| key[1] }).to eq([ ClickHelpers::START ])
  end

  it "refuses what doesn't fit, before reading it" do
    send_clicks([])
    expect(failure).to eq([ 422, "invalid" ])
    send_clicks(Array.new(501) { click })
    expect(failure).to eq([ 422, "invalid" ])
    post "/v1/clicks", params: { clicks: "many" }, as: :json
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "asks to come back later when a partition is full, and takes nothing of it" do
    Pipeline.settings.max_backlog = 2
    full = -> { Array.new(8) { |p| Pipeline.redis.call("XLEN", Pipeline.stream(p)) }.min >= 2 }
    ingest(click) until full.call
    send_clicks(Array.new(30) { click })
    expect(response.headers["Retry-After"]).to eq("1")
    expect(json["retry_later"]).to eq(30)
    later = json["results"].map { |result| result["click_id"] }

    Pipeline.settings.max_backlog = 200_000
    send_clicks(later.map { |id| click(id:) })
    expect(statuses.uniq).to eq([ "accepted" ]) # not "duplicate": nothing was remembered
  ensure
    Pipeline.settings.max_backlog = 200_000
  end

  it "accepts a click once when the retries come at the same moment" do
    same = click
    results = race(10) { Ingest.call([ same ]).first[:status] }
    expect(results.tally).to eq("accepted" => 1, "duplicate" => 9)
  end
end
