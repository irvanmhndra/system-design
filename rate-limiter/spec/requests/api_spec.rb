require "rails_helper"

RSpec.describe "API", type: :request do
  def json = JSON.parse(response.body)
  def limits = response.headers.values_at("RateLimit-Limit", "RateLimit-Remaining", "RateLimit-Reset")
  def from(ip, **headers) = { "X-Forwarded-For" => ip }.merge(headers.transform_keys(&:to_s))
  def statuses(count) = Array.new(count) { yield && response.status }.tally

  it "says how much is left, and when to come back" do
    get "/api/token-bucket", headers: from("1.1.1.1")
    expect([ response.status, json, limits ]).to eq([ 200, { "ok" => true }, %w[10 9 1] ])
    expect(statuses(11) { get "/api/token-bucket", headers: from("1.1.1.1") }).to eq(200 => 9, 429 => 2)
    expect([ response.headers["Retry-After"], json.dig("error", "code"), limits ]).to eq([ "1", "rate_limited", %w[10 0 1] ])
    get "/api/token-bucket", headers: from("1.1.1.2")
    expect(response).to have_http_status(:ok)
    get "/api/sliding-log", headers: from("1.1.1.1")
    expect(response).to have_http_status(:ok)
  end

  it "gives keys their plan, and unknown keys nothing" do
    get "/api/search", headers: from("2.2.2.1", Authorization: "Bearer demo-pro")
    expect(limits.first).to eq("500")
    get "/api/search", headers: from("2.2.2.1", Authorization: "Bearer demo-free")
    expect(limits.first).to eq("30")
    # A new made-up key each time is still the same address.
    expect(statuses(25) { get "/api/search", headers: from("2.2.2.1", Authorization: "Bearer #{SecureRandom.hex}") }).to eq(200 => 20, 429 => 5)
    # And somebody's key is one caller from any address.
    expect(statuses(40) { |i| get "/api/search", headers: from("3.3.3.#{rand(200)}", Authorization: "Bearer demo-free") }).to eq(200 => 29, 429 => 11)
  end

  it "doesn't let people choose their address" do
    # The proxy adds the real one at the end; what stands before it is theirs.
    expect(statuses(12) { get "/api/sliding-log", headers: from("#{rand(1..200)}.9.9.9, 4.4.4.4") }).to eq(200 => 10, 429 => 2)
    # Straight from the internet, nothing in the header counts.
    expect(statuses(12) { get "/api/sliding-log", headers: from("#{rand(1..200)}.9.9.9"), env: { "REMOTE_ADDR" => "5.5.5.5" } }).to eq(200 => 10, 429 => 2)
    # A header that some proxies use and ours doesn't.
    expect(statuses(12) { get "/api/sliding-log", headers: from("6.6.6.6", "Client-IP": "#{rand(1..200)}.7.7.7") }).to eq(200 => 10, 429 => 2)
    # Nonsense counts as the one who sent it.
    expect(statuses(12) { get "/api/sliding-log", headers: from("#{SecureRandom.hex}"), env: { "REMOTE_ADDR" => "10.0.0.7" } }).to eq(200 => 10, 429 => 2)
    # One customer has a whole /64.
    expect(statuses(12) { get "/api/sliding-log", headers: from("2001:db8:1:2::#{rand(65_535).to_s(16)}") }).to eq(200 => 10, 429 => 2)
    get "/api/sliding-log", headers: from("2001:db8:1:3::1")
    expect(response).to have_http_status(:ok)
  end

  def login(email, ip, path = "/api/login") = post(path, params: { email:, password: "x" }, headers: from(ip), as: :json)

  it "stops password guessing from one address and from many" do
    i = 0
    expect(statuses(22) { login("user#{i += 1}@x.com", "8.8.8.8") }).to eq(401 => 20, 429 => 2)
    # Other spellings of the account, other spellings of the path.
    emails = [ "ann@x.com", " ANN@x.com", "Ann@X.com ", "ａnn@x.com" ]
    paths = [ "/api/login", "/api/login/", "//api//login", "/api/login.json" ]
    app = Rack::MockRequest.new(Rails.application) # the contract knows only the normal path
    results = Array.new(20) do |n|
      app.post("http://localhost#{paths[n % 4]}", input: { email: emails[n / 4 % 4], password: "x" }.to_json, "CONTENT_TYPE" => "application/json", "REMOTE_ADDR" => "9.9.9.#{n + 1}").status
    end
    expect(results.tally).to eq(401 => 5, 429 => 15)
  end

  it "answers odd requests" do
    post "/api/login", params: "{", headers: from("8.8.4.4", "Content-Type": "application/json")
    expect([ response.status, json.dig("error", "code") ]).to eq([ 400, "invalid" ])
    [ {}, { email: [ "a" ], password: "x" }, { email: "a", password: 5 }, { email: { a: 1 }, password: "x" } ].each do |params|
      post "/api/login", params:, headers: from("8.8.4.4"), as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end
    post "/api/login", params: %({"email":"\\ud800","password":"x"}), headers: from("8.8.4.4", "Content-Type": "application/json")
    expect(response.status).to be_in([ 400, 401, 422 ])
    get "/api/search", headers: from("not an address", Authorization: "Bearer \xff")
    expect(response).to have_http_status(:ok)
  end

  it "gives the place back when the action is done, or fails" do
    3.times { get "/api/report", params: { ms: 0 }, headers: from("1.2.3.4") }
    expect(response).to have_http_status(:ok)
    allow_any_instance_of(DemoController).to receive(:sleep).and_raise("broken")
    3.times { get "/api/report", headers: from("1.2.3.5") rescue nil }
    allow_any_instance_of(DemoController).to receive(:sleep).and_call_original
    get "/api/report", params: { ms: 0 }, headers: from("1.2.3.5")
    expect(response).to have_http_status(:ok)
  end

  it "refuses the third report at the same time" do
    results = race(3) do
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.get("/api/report", params: { ms: 300 }, headers: from("1.2.3.6"))
      session.response.status
    end
    expect(results.tally).to eq(200 => 2, 429 => 1)
  end

  it "keeps search open and login closed without Redis" do
    Limits.settings.redis_url = "redis://127.0.0.1:1/0"
    Limiter.reset
    expect(statuses(25) { get "/api/search", headers: from("1.1.1.9") }).to eq(200 => 20, 429 => 5)
    expect(statuses(15) { get "/api/fixed-window", headers: from("1.1.1.9") }).to eq(200 => 15)
    login("ann@x.com", "1.1.1.9")
    expect([ response.status, json.dig("error", "code"), response.headers["Retry-After"] ]).to eq([ 503, "unavailable", "1" ])
    get "/v1/limits"
    expect(json["redis"]).to eq("away")
  end

  it "shows the rules" do
    get "/api/search", headers: from("1.1.1.10")
    get "/v1/limits"
    expect(json).to include("redis" => "ok", "counts" => include("search.allowed" => 1, "redis" => 1))
    expect(json["rules"].find { |rule| rule["name"] == "search" }).to include("limit" => 60, "burst" => 20, "per_seconds" => 60)
  end
end
