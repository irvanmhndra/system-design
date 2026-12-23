require "rails_helper"

RSpec.describe "Short links" do
  def shorten(body) = post("/v1/links", params: body, as: :json)

  describe "POST /v1/links" do
    it "creates a 7-char base62 code" do
      shorten(url: "https://example.com/a/very/long/path?x=1")
      expect(response).to have_http_status(:created)
      expect(json["code"]).to match(/\A[0-9a-zA-Z]{7}\z/)
      expect(json["short_url"]).to end_with("/#{json["code"]}")
    end

    it "retries when a random code collides (the unique index catches it)" do
      Link.create!(code: "taken12", long_url: "https://a.com")
      codes = %w[taken12 fresh34].each
      link = Links::Create.call(url: "https://b.com", generator: -> { codes.next })
      expect(link.code).to eq("fresh34")
    end

    it "supports custom aliases, once" do
      shorten(url: "https://example.com", alias: "promo-2026")
      expect(json["code"]).to eq("promo-2026")
      shorten(url: "https://other.com", alias: "promo-2026")
      expect(response).to have_http_status(:conflict)
      expect(json.dig("error", "code")).to eq("alias_taken")
    end

    it "rejects bad and private URLs" do
      [ "not a url", "ftp://example.com", "http://localhost:3000/admin", "http://10.0.0.5/",
        "http://172.16.0.9/", "http://[::1]/", "http://LOCALHOST/" ].each do |url|
        shorten(url:)
        expect(response).to have_http_status(:unprocessable_content), "expected 422 for #{url}"
      end
    end

    it "refuses an expiry it can't read or that has passed, instead of making a link that never expires" do
      [ "next week", 1.minute.ago.iso8601 ].each do |expires_at|
        shorten(url: "https://example.com", expires_at:)
        expect(response).to have_http_status(:unprocessable_content), "expected 422 for #{expires_at}"
      end
    end

    it "rate limits link creation per IP" do
      LinksController::CREATE_LIMIT.times { shorten(url: "https://example.com") }
      shorten(url: "https://example.com")
      expect(response).to have_http_status(:too_many_requests)
    end
  end

  describe "GET /:code" do
    let!(:link) { Link.create!(code: "abc1234", long_url: "https://example.com/landing") }

    it "redirects with 302 and serves repeats from the cache" do
      get "/abc1234"
      expect(response).to have_http_status(:found)
      expect(response.location).to eq("https://example.com/landing")

      link.delete # gone from the DB...
      get "/abc1234"
      expect(response.location).to eq("https://example.com/landing") # ...still served from Redis
    end

    it "404s unknown codes and caches the miss" do
      get "/nope999"
      expect(response).to have_http_status(:not_found)
      expect(RedisStore.client.get("link:nope999")).to eq(Links::Resolve::MISSING)
    end

    it "opens a new alias at once, also when somebody tried it a moment before it existed" do
      get "/launch-day" # cached as missing
      shorten(url: "https://example.com/launch", alias: "launch-day")
      get "/launch-day"
      expect(response.location).to eq("https://example.com/launch")
    end

    it "keeps redirecting from Postgres while Redis is down" do
      allow(RedisStore).to receive(:client).and_return(Redis.new(url: "redis://127.0.0.1:1", reconnect_attempts: 0))
      get "/abc1234"
      expect(response.location).to eq("https://example.com/landing")
    end

    it "404s expired links" do
      Link.create!(code: "old0001", long_url: "https://example.com", expires_at: 1.minute.ago)
      get "/old0001"
      expect(response).to have_http_status(:not_found)
    end

    it "never caches a link longer than it lives" do
      Link.create!(code: "soon001", long_url: "https://example.com", expires_at: 30.seconds.from_now)
      get "/soon001"
      expect(RedisStore.client.ttl("link:soon001")).to be <= 30
    end
  end

  describe "click counting (write-behind)" do
    before { Link.create!(code: "hot0001", long_url: "https://example.com") }

    it "counts in Redis on redirect and aggregates into one row per day" do
      3.times { get "/hot0001" }
      expect(DailyClick.count).to eq(0) # the redirect path never writes to Postgres

      FlushClicksJob.perform_now
      expect(DailyClick.find_by(code: "hot0001", day: Date.current).clicks).to eq(3)

      2.times { get "/hot0001" }
      FlushClicksJob.perform_now
      expect(DailyClick.find_by(code: "hot0001").clicks).to eq(5) # added, not overwritten
      expect(DailyClick.count).to eq(1)
    end

    it "shows live stats including clicks not flushed yet" do
      2.times { get "/hot0001" }
      FlushClicksJob.perform_now
      get "/hot0001"
      get "/v1/links/hot0001/stats"
      expect(json).to include("total_clicks" => 3)
    end

    it "recovers a snapshot left behind by a crashed flush" do
      RedisStore.client.hset("clicks:#{Date.current.iso8601}:flushing:dead", "hot0001", 4)
      FlushClicksJob.perform_now
      expect(DailyClick.find_by(code: "hot0001").clicks).to eq(4)
    end
  end
end
