RSpec.describe Exchange::Api do
  let(:sequencer) { Exchange::Sequencer.new(@dir, sync: false) }
  let(:http) { Rack::MockRequest.new(Rack::Lint.new(described_class.new(sequencer))) }

  after { sequencer.close }

  def call(method, path, body = nil, token: nil)
    options = { "CONTENT_TYPE" => "application/json", input: body.is_a?(String) ? body : body.to_json }
    options["HTTP_AUTHORIZATION"] = "Bearer #{token}" if token
    response = http.request(method, path, options)
    [ response.status, JSON.parse(response.body) ]
  end

  def join(name) = call("POST", "/v1/accounts", { name: })[1]["token"]
  def order(token, **fields) = call("POST", "/v1/orders", { symbol: "KOPI", side: "buy", price: 100, quantity: 5, **fields }, token:)

  it "takes orders and shows what came of them" do
    ann, bob = join("Ann"), join("Bob")
    status, result = order(ann, client_id: "a-1")
    expect([ status, result["order"] ]).to match([ 201, include("status" => "open", "filled" => 0) ])
    expect(order(ann, client_id: "a-1")[0]).to eq(200)
    expect(call("GET", "/v1/market/KOPI")[1]).to include("buy" => [ [ 100, 5, 1 ] ], "sell" => [])
    _, sold = order(bob, side: "sell", quantity: 2, kind: "market", price: nil)
    expect(sold["trades"]).to match([ include("price" => 100, "quantity" => 2, "taker" => "sell") ])
    id = result["order"]["id"]
    expect(call("GET", "/v1/orders/#{id}", token: ann)[1]).to include("filled" => 2, "average_price" => 100.0)
    expect(call("GET", "/v1/orders/#{id}", token: bob)[0]).to eq(404)
    expect(call("DELETE", "/v1/orders/#{id}", token: bob)[0]).to eq(404)
    expect(call("DELETE", "/v1/orders/#{id}", token: ann)).to match([ 200, include("order" => include("status" => "cancelled")) ])
    expect(call("GET", "/v1/account", token: ann)[1]).to include("cash" => { "free" => 9_999_800, "held" => 0 }, "orders" => [])
    expect(call("GET", "/v1/market/KOPI")[1]["trades"].size).to eq(1)
    expect(File.read(File.join(@dir, "journal"))).not_to include(ann)
  end

  it "keeps nonsense out of the journal" do
    ann = join("Ann")
    before = sequencer.engine.sequence
    [ { symbol: "GOLD" }, { side: "both" }, { kind: "magic" }, { price: 0 }, { price: 1.5 }, { price: "100" }, { price: nil }, { price: 10**10 }, { quantity: 0 }, { quantity: -5 },
      { quantity: 2_000_000 }, { quantity: 1.0 }, { kind: "market" }, { client_id: "" }, { client_id: 5 }, { client_id: "a b" }, { client_id: "x" * 61 }, { symbol: [ "KOPI" ] } ].each do |bad|
      expect(order(ann, **bad)).to match([ 422, include("error" => include("code" => "invalid")) ]), bad.to_s
    end
    [ "", "{", "[]", "5", "null", "\xff", '{"name":"\ud800"}' ].each { |text| expect(call("POST", "/v1/accounts", text)[0]).to eq(400), text.inspect }
    [ {}, { name: "" }, { name: 5 }, { name: "x" * 41 } ].each { |body| expect(call("POST", "/v1/accounts", body)[0]).to eq(422) }
    expect(call("POST", "/v1/accounts", "x" * 20_000)[0]).to eq(413)
    [ nil, "x", "tk_#{'0' * 40}" ].each { |token| expect(call("GET", "/v1/account", token:)[0]).to eq(401) }
    [ [ "GET", "/v1/market/GOLD" ], [ "GET", "/nope" ], [ "PUT", "/v1/orders" ], [ "GET", "/v1/orders/abc" ], [ "GET", "/../Gemfile" ] ].each { |method, path| expect(call(method, path)[0]).to eq(404) }
    expect(sequencer.engine.sequence).to eq(before)
    expect(order(ann, price: 1_000_000_000)).to match([ 422, include("error" => include("code" => "too_little")) ])
    expect(call("DELETE", "/v1/orders/999", token: ann)[0]).to eq(404)
  end

  it "says when it doesn't know" do
    ann = join("Ann")
    allow(sequencer).to receive(:submit).and_raise(Exchange::Sequencer::Unknown)
    expect(order(ann)).to match([ 504, include("error" => include("code" => "unknown")) ])
    allow(sequencer).to receive(:submit).and_raise(Exchange::Sequencer::Full)
    expect(order(ann)).to match([ 503, include("error" => include("code" => "busy")) ])
  end

  it "serves the page" do
    %w[/ /app.js /app.css].each { |path| expect(http.get(path).status).to eq(200) }
    expect(call("GET", "/up")[0]).to eq(200)
  end
end
