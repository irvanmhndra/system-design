require "rails_helper"

RSpec.describe "API", type: :request do
  let(:ann) { SecureRandom.uuid }
  let(:admin) { { "Authorization" => "Bearer #{Typeahead.settings.admin_token}" } }

  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]
  def search(query, as: ann) = post("/v1/searches", params: { query: }, headers: { "X-Session-Id" => as }, as: :json)
  def typed(text, **options) = get("/v1/suggestions", params: { q: text, **options })

  def published(counts)
    searched(counts)
    nodes
    publish
  end

  it "suggests what people searched for" do
    3.times { search("  New   YORK ", as: SecureRandom.uuid) }
    search("newspaper")
    expect(json).to eq("counted" => true)
    search("newspaper")
    expect(json).to eq("counted" => false)
    SearchLog.flush
    nodes
    publish
    typed("NEW")
    expect(json).to eq("query" => "new", "version" => 1, "complete" => true, "suggestions" => [ "new york", "newspaper" ])
    expect(response.headers["Cache-Control"]).to include("public", "max-age=30")
    typed("new ")
    expect(json["suggestions"]).to eq([ "new york" ]) # the next word has begun
    typed("", limit: 1)
    expect(json["suggestions"]).to eq([ "new york" ])
  end

  it "answers before there is anything to answer with, and for texts that nobody searches for" do
    typed("a")
    expect(json).to eq("query" => "a", "version" => nil, "complete" => false, "suggestions" => [])
    expect(response.headers["Cache-Control"]).to eq("no-store") # or "nothing" stays for a while after the first version is there
    typed("x" * 500)
    expect(json["suggestions"]).to eq([])
  end

  it "doesn't let half an answer be cached" do
    published({ tea: 1 })
    @nodes.each(&:close)
    typed("t")
    expect([ response.status, json["complete"], response.headers["Cache-Control"] ]).to eq([ 200, false, "no-store" ])
  end

  it "checks what it is given" do
    [ {}, { q: [ "a" ] }, { q: "a", limit: 0 }, { q: "a", limit: 11 }, { q: "a", limit: "x" } ].each do |params|
      get("/v1/suggestions", params:)
      expect(failure).to eq([ 422, "invalid" ]), params.inspect
    end
    get "/v1/suggestions?q=%ff"
    expect(failure).to eq([ 400, "invalid" ])
    [ "", "  ", "x" * 61, nil, 5, [ "a" ] ].each do |query|
      search(query)
      expect(failure).to eq([ 422, "invalid" ]), query.inspect
    end
    search("tea", as: "me")
    expect(failure).to eq([ 422, "invalid" ])
    post "/v1/searches", params: "{", headers: { "X-Session-Id" => ann, "Content-Type" => "application/json" }
    expect(failure).to eq([ 400, "invalid" ])
    [ %({"query":"\\ud800"}), %({"query":"a\xff"}) ].each do |body|
      post "/v1/searches", params: body, headers: { "X-Session-Id" => ann, "Content-Type" => "application/json" }
      expect(response.status).to be_in([ 400, 422 ]), body.inspect
      expect(json.dig("error", "code")).to eq("invalid")
    end
    search("a\u0000b") # Postgres can't store a NUL
    expect(response).to have_http_status(:accepted)
    SearchLog.flush
    expect(Phrase.pluck(:text)).to eq([ "a b" ])
  end

  it "knows phrases in any script" do
    search("Ünlü ŞARKI")
    search("日本 語")
    get "/v1/history", params: { q: "ün" }, headers: { "X-Session-Id" => ann }
    expect(json["searches"]).to eq([ "ünlü şarki" ])
    SearchLog.flush
    nodes
    publish
    typed("日")
    expect(json["suggestions"]).to eq([ "日本 語" ])
  end

  it "keeps a history for one session only, and forgets it when asked" do
    [ "tea", "tennis", "coffee", "tea" ].each { |query| search(query) }
    mine = ->(session, q) { get("/v1/history", params: { q: }, headers: { "X-Session-Id" => session }) && json["searches"] }
    expect(mine.call(ann, "te")).to eq(%w[tea tennis])
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(mine.call(SecureRandom.uuid, "te")).to eq([])
    60.times { |i| search("query #{i}") }
    expect(Typeahead.redis.call("ZCARD", History.key(ann))).to eq(50)
    delete "/v1/history", headers: { "X-Session-Id" => ann }
    expect(response).to have_http_status(:no_content)
    expect(mine.call(ann, "")).to eq([])
  end

  it "says so when Redis is away" do
    allow(History).to receive(:add).and_raise(RedisClient::CannotConnectError)
    search("tea")
    expect(failure).to eq([ 503, "unavailable" ])
  end

  it "blocks whole words at once, also in answers that were cached" do
    published({ "ass kicking" => 9, "assignment help" => 5, "as brass" => 3, "as if" => 1 })
    typed("as")
    expect(json["suggestions"]).to eq([ "ass kicking", "assignment help", "as brass", "as if" ])
    post("/v1/admin/blocked_terms", params: { term: " ASS " }, headers: admin, as: :json)
    expect([ response.status, json ]).to eq([ 201, { "term" => "ass" } ])
    post("/v1/admin/blocked_terms", params: { term: "ass" }, headers: admin, as: :json) # twice is fine
    expect(response).to have_http_status(:created)
    typed("as")
    expect(json["suggestions"]).to eq([ "assignment help", "as brass", "as if" ])
    get "/v1/admin/blocked_terms", headers: admin
    expect(json).to eq("terms" => [ "ass" ])
    delete "/v1/admin/blocked_terms", params: { term: "ass" }, headers: admin
    expect(response).to have_http_status(:no_content)
    delete "/v1/admin/blocked_terms", params: { term: "ass" }, headers: admin
    expect(failure).to eq([ 404, "not_found" ])
    post("/v1/admin/blocked_terms", params: { term: "" }, headers: admin, as: :json)
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "shows and changes versions, for admins" do
    published({ tea: 1 })
    get "/v1/admin/status", headers: admin
    expect(json.slice("active", "target", "pinned")).to eq("active" => 1, "target" => nil, "pinned" => false)
    expect(json["nodes"].map { |n| n["versions"] }.uniq).to eq([ [ 1 ] ])
    post "/v1/admin/builds", headers: admin
    expect([ response.status, Serving.row.build_requested ]).to eq([ 202, true ])
    publish
    post "/v1/admin/snapshots/1/activate", headers: admin
    expect(json).to eq("active" => 2, "target" => 1, "pinned" => true)
    delete "/v1/admin/pin", headers: admin
    expect(Serving.row.pinned).to be(false)
    post "/v1/admin/snapshots/2/activate", headers: admin # the active one: there is nothing to load
    expect(json).to eq("active" => 2, "target" => nil, "pinned" => true)
    %w[99 2x 99999999999999999999].each do |version|
      post "/v1/admin/snapshots/#{version}/activate", headers: admin
      expect(failure).to eq([ 404, "not_found" ]), version
    end
    post "/v1/admin/snapshots/99/activate", headers: admin
    expect(failure).to eq([ 404, "not_found" ])
    Snapshot.create!(state: "rejected")
    post "/v1/admin/snapshots/#{Snapshot.last.id}/activate", headers: admin
    expect(failure).to eq([ 409, "not_ready" ])
  end

  it "keeps others out of the admin API, and everybody when there is no token" do
    calls = [ [ :get, "status" ], [ :post, "builds" ], [ :post, "snapshots/1/activate" ], [ :delete, "pin" ], [ :get, "blocked_terms" ], [ :post, "blocked_terms" ], [ :delete, "blocked_terms" ] ]
    calls.each do |verb, path|
      send(verb, "/v1/admin/#{path}", headers: { "Authorization" => "Bearer nope" })
      expect(failure).to eq([ 401, "unauthorized" ]), path
    end
    Typeahead.settings.admin_token = nil
    get "/v1/admin/status", headers: { "Authorization" => "Bearer " }
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
