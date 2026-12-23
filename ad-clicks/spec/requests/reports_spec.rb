require "rails_helper"

RSpec.describe "Reading the counts", type: :request do
  let(:start) { ClickHelpers::START }

  before do
    at(start + 150_000) # 2.5 windows later
    ingest(Array.new(3) { click }, click(country: "SG"), click(at: start + 60_000), click(ad_id: ad(2).id, at: start + 60_000))
    @consumers = aggregators
    drain(@consumers)
  end

  def window_params(from, to, extra = {}) = { from: Pipeline.time(from).iso8601, to: Pipeline.time(to).iso8601, **extra }.to_query

  it "gives every window, also empty ones, and says which are final" do
    api_get "/v1/ads/#{ad.id}/clicks?#{window_params(start - 60_000, start + 180_000)}"
    expect(response).to have_http_status(:ok)
    expect(json["windows"].map { |w| w.values_at("clicks", "final") }).to eq([ [ 0, true ], [ 4, true ], [ 1, true ], [ 0, false ] ])
    expect(json["total"]).to eq(5)
    expect(json["final_until"]).to eq(Pipeline.time(start + 135_000).iso8601(3)) # newest click - 15 s

    api_get "/v1/ads/#{ad.id}/clicks?#{window_params(start, start + 60_000, country: 'SG')}"
    expect(json["total"]).to eq(1)
  end

  it "defaults to the last hour" do
    api_get "/v1/ads/#{ad.id}/clicks"
    expect(json["windows"].size).to eq(60)
    expect(json["windows"].last["start"]).to eq(Pipeline.time(start + 120_000).iso8601(3))
  end

  it "ranks your ads, and only yours" do
    other = ad(1, owner: "Other")
    expect(ingest(click(ad_id: other.id, at: start + 60_000))).to eq([ "unknown_ad" ]) # ingest's list of ads is a few seconds old
    AdDirectory.reset!
    ingest(click(ad_id: other.id, at: start + 60_000))
    drain(@consumers)
    api_get "/v1/top?seconds=120"
    expect(json["ads"].map { |a| a.values_at("ad_id", "clicks") }).to eq([ [ ad.id, 5 ], [ ad(2).id, 1 ] ])
    expect(json["final"]).to be(true)

    api_get "/v1/top?seconds=60&limit=1"
    expect(json["ads"].size).to eq(1)
    api_get "/v1/top", as: "Other"
    expect(json["ads"].map { |a| a["ad_id"] }).to eq([ ad(1, owner: "Other").id ])
  end

  it "doesn't show anyone else's ad, not even that it exists" do
    api_get "/v1/ads/#{ad.id}/clicks", as: "Other"
    expect(failure).to eq([ 404, "not_found" ])
    api_get "/v1/ads", as: "Other"
    expect(json["ads"]).to eq([])
  end

  it "lists and creates ads" do
    api_post "/v1/ads", { name: "Winter sale" }
    expect(response).to have_http_status(:created)
    api_get "/v1/ads"
    expect(json["ads"].map { |a| a["name"] }).to eq([ "Acme 1", "Acme 2", "Winter sale" ])
    api_post "/v1/ads", { name: "" }
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "shows how far behind the pipeline is" do
    Ingest.call([ click ]) # not handled yet
    api_get "/v1/pipeline"
    partitions = json["partitions"]
    expect(partitions.size).to eq(8)
    expect(partitions.sum { |p| p["backlog"] }).to be >= 1
    expect(partitions.map { |p| p["aggregator"]["owner"] }.uniq).to eq([ "a" ])
    expect(partitions.map { |p| p["archiver"]["owner"] }.uniq).to eq([ nil ])
  end

  it "explains what is wrong with the question" do
    [
      "/v1/ads/#{ad.id}/clicks?from=yesterday", "/v1/ads/#{ad.id}/clicks?#{window_params(start, start - 60_000)}",
      "/v1/ads/#{ad.id}/clicks?#{window_params(start - 90_000_000, start)}", "/v1/ads/#{ad.id}/clicks?country=Indonesia",
      "/v1/top?seconds=0", "/v1/top?seconds=x", "/v1/top?limit=101", "/v1/top?seconds=86401"
    ].each do |path|
      api_get path
      expect(failure).to eq([ 422, "invalid" ]), path
    end
  end

  it "needs a key" do
    get "/v1/ads"
    expect(failure).to eq([ 401, "unauthorized" ])
    get "/v1/top", headers: { "Authorization" => "Bearer ak_nonsense" }
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
