require "rails_helper"

RSpec.describe "Odd input", type: :request do
  it "answers invalid for a click that is a list" do
    post "/v1/clicks", params: { clicks: [ [ 1, 2, 3 ], [ "a", "b" ] ] }, as: :json
    expect(response).to have_http_status(:accepted)
    expect(json["results"].map { |result| result["status"] }).to eq(%w[invalid invalid])
  end

  it "reads numbers as decimal" do
    api_get "/v1/top?seconds=010"
    expect(json["to"] > json["from"]).to be(true)
    expect(Time.iso8601(json["to"]) - Time.iso8601(json["from"])).to eq(60) # 10 s rounds up to one window, not 8 s
    api_get "/v1/top?seconds=0x10"
    expect(failure).to eq([ 422, "invalid" ])
    api_get "/v1/top?seconds[]=1"
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "says the click log is unavailable, so that clients send again" do
    allow(Ingest).to receive(:call).and_raise(RedisClient::CannotConnectError)
    post "/v1/clicks", params: { clicks: [ click ] }, as: :json
    expect(failure).to eq([ 503, "unavailable" ])
    expect(response.headers["Retry-After"]).to eq("1")
  end
end
