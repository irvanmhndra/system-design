require "rails_helper"

RSpec.describe "API", type: :request do
  let(:shop) { merchant }
  let(:admin) { { "Authorization" => "Bearer #{Pay.settings.admin_token}" } }

  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]
  def auth(who = shop) = { "Authorization" => "Bearer #{key_of(who)}" }
  def send_json(path, body = {}, key: SecureRandom.uuid, as: shop) = post(path, params: body, headers: auth(as).merge({ "Idempotency-Key" => key }.compact), as: :json)
  def order(**changes) = { amount: 1000, currency: "USD", source: "tok_ok" }.merge(changes)

  it "goes from a new merchant to a payout" do
    post "/v1/merchants", params: { name: " Kopi " }, as: :json
    expect(response).to have_http_status(:created)
    key = json["api_key"]
    expect(json).to include("name" => "Kopi", "webhook_url" => nil)
    expect(Merchant.last.attributes.values.join).not_to include(key)
    headers = { "Authorization" => "Bearer #{key}" }
    get("/v1/balance", headers:)
    expect(json).to eq("balances" => [])
    get("/v1/payments", headers:)
    expect(json).to eq("payments" => [])

    post "/v1/payments", params: order(amount: 10_000, description: "Beans"), headers: headers.merge("Idempotency-Key" => "1"), as: :json
    expect([ response.status, json["status"], json["fee"], json["description"] ]).to eq([ 201, "captured", 320, "Beans" ])
    id = json["id"]
    post "/v1/payments/#{id}/refunds", params: { amount: 1000 }, headers: headers.merge("Idempotency-Key" => "2"), as: :json
    expect([ response.status, json["kind"], json["status"], json["payment_id"] ]).to eq([ 201, "refund", "succeeded", id ])
    release
    get("/v1/balance", headers:)
    expect(json["balances"]).to eq([ { "currency" => "USD", "pending" => 0, "available" => 8680 } ])
    post "/v1/payouts", params: { amount: 8680, currency: "USD" }, headers: headers.merge("Idempotency-Key" => "3"), as: :json
    expect([ response.status, json["status"], json["payment_id"] ]).to eq([ 201, "succeeded", nil ])
    get("/v1/payouts", headers:)
    expect(json["payouts"].size).to eq(1)
    get("/v1/payments/#{id}", headers:)
    expect(json["operations"].map { |op| op["kind"] }).to eq(%w[charge refund])
    get("/v1/events", headers:)
    expect(json["events"].map { |e| e["type"] }).to eq(%w[payout.paid payment.refunded payment.captured])
  end

  it "answers a repeated request with the same payment, and tells how it ended" do
    send_json("/v1/payments", order(source: "tok_timeout"), key: "a")
    expect([ response.status, json["status"], json["pending_operation"] ]).to eq([ 202, "processing", "charge" ])
    id = json["id"]
    send_json("/v1/payments", order(source: "tok_timeout"), key: "a") # too early to ask the provider again
    expect([ response.status, json["id"], response.headers["Idempotency-Replayed"] ]).to eq([ 202, id, "true" ])
    work
    send_json("/v1/payments", order(source: "tok_timeout"), key: "a")
    expect([ response.status, json["id"], json["status"] ]).to eq([ 201, id, "captured" ])
    expect(charges.size).to eq(1)

    send_json("/v1/payments", order(source: "tok_timeout", amount: 1001), key: "a")
    expect(failure).to eq([ 422, "idempotency_key_reused" ])
    send_json("/v1/payments/#{id}/refunds", {}, key: "a")
    expect(failure).to eq([ 422, "idempotency_key_reused" ])
    [ nil, "", "a b", "x" * 256 ].each do |key|
      send_json("/v1/payments", order, key:)
      expect(failure).to eq([ 400, "idempotency_key_required" ]), key.inspect
    end
  end

  it "asks the provider itself when the client comes back later" do
    send_json("/v1/payments", order(source: "tok_error"), key: "a")
    expect(response).to have_http_status(:accepted)
    travel(1.minute) { send_json("/v1/payments", order(source: "tok_error"), key: "a") }
    expect([ response.status, json["status"] ]).to eq([ 201, "captured" ])
  end

  it "reserves, captures and cancels" do
    send_json("/v1/payments", order(capture: false))
    id = json["id"]
    send_json("/v1/payments/#{id}/capture", { amount: 1001 })
    expect(failure).to eq([ 422, "invalid" ])
    send_json("/v1/payments/#{id}/capture", { amount: 600 })
    expect([ response.status, json["status"], json["captured_amount"] ]).to eq([ 201, "captured", 600 ])
    send_json("/v1/payments/#{id}/void")
    expect(failure).to eq([ 409, "conflict" ])
    send_json("/v1/payments", order(capture: false))
    send_json("/v1/payments/#{json['id']}/void")
    expect([ response.status, json["status"] ]).to eq([ 201, "canceled" ])
    send_json("/v1/payouts", { amount: 1, currency: "USD" })
    expect(failure).to eq([ 409, "insufficient_balance" ])
  end

  it "refuses what isn't money, or a card number" do
    [ { amount: 0 }, { amount: -5 }, { amount: 10.5 }, { amount: "1000" }, { amount: 10**11 }, { amount: nil }, { currency: "usd" }, { currency: nil }, { currency: [ "USD" ] },
      { source: "4242424242424242" }, { source: "tok_4242424242424242" }, { source: nil }, { source: { a: 1 } }, { capture: "no" }, { description: "x" * 201 }, { description: "a\0b" }, { description: 5 } ].each do |change|
      send_json("/v1/payments", order(**change))
      expect(failure).to eq([ 422, "invalid" ]), change.inspect
    end
    expect(Payment.count + IdempotencyKey.count).to eq(0)
    post "/v1/payments", params: "{", headers: auth.merge("Content-Type" => "application/json", "Idempotency-Key" => "x")
    expect(failure).to eq([ 400, "invalid" ])
    post "/v1/payments", params: %({"amount":1,"currency":"USD","source":"tok_ok","description":"\\ud800"}), headers: auth.merge("Content-Type" => "application/json", "Idempotency-Key" => "x")
    expect(response.status).to be_in([ 400, 422 ])
    get "/v1/payments?before=%ff", headers: auth
    expect(failure).to eq([ 400, "invalid" ])
    [ "ftp://x.y", "not a url", "http://user:pass@x.y/", "javascript:alert(1)" ].each do |webhook_url|
      patch "/v1/merchant", params: { webhook_url: }, headers: auth, as: :json
      expect(failure).to eq([ 422, "invalid" ]), webhook_url
    end
    patch "/v1/merchant", params: { webhook_url: "https://shop.example/hooks" }, headers: auth, as: :json
    patch "/v1/merchant", params: { webhook_url: nil }, headers: auth, as: :json
    expect(json["webhook_url"]).to be_nil
    post "/v1/merchants", params: { name: "" }, as: :json
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "keeps merchants out of each other's business" do
    mine = pay(shop, capture: false)
    other = merchant
    get "/v1/payments/#{mine.uid}", headers: auth(other)
    expect(failure).to eq([ 404, "not_found" ])
    %w[capture void refunds].each do |action|
      send_json("/v1/payments/#{mine.uid}/#{action}", {}, as: other)
      expect(failure).to eq([ 404, "not_found" ]), action
    end
    get "/v1/payments", headers: auth(other), params: { before: mine.uid }
    expect(failure).to eq([ 404, "not_found" ])
    get "/v1/payments", headers: auth(other)
    expect(json["payments"]).to eq([])
    get "/v1/events", headers: auth(other)
    expect(json["events"]).to eq([])
    expect(mine.reload.status).to eq("authorized")
  end

  it "wants to know who asks" do
    [ [ :get, "merchant" ], [ :patch, "merchant" ], [ :get, "balance" ], [ :get, "payments" ], [ :post, "payments" ], [ :get, "payments/x" ], [ :post, "payments/x/capture" ], [ :post, "payments/x/void" ],
      [ :post, "payments/x/refunds" ], [ :get, "payouts" ], [ :post, "payouts" ], [ :get, "events" ], [ :get, "admin/audit" ], [ :get, "admin/discrepancies" ], [ :post, "admin/discrepancies/1/resolve" ] ].each do |verb, path|
      send(verb, "/v1/#{path}", headers: { "Authorization" => "Bearer sk_#{'x' * 40}" })
      expect(failure).to eq([ 401, "unauthorized" ]), path
    end
    Pay.settings.admin_token = nil
    get "/v1/admin/audit", headers: { "Authorization" => "Bearer " }
    expect(failure).to eq([ 401, "unauthorized" ])
  end

  it "gives pages" do
    5.times { |i| pay(shop, 100 + i) }
    get "/v1/payments", params: { limit: 2 }, headers: auth
    expect(json["payments"].map { |p| p["amount"] }).to eq([ 104, 103 ])
    get "/v1/payments", params: { limit: 100, before: json["payments"].last["id"] }, headers: auth
    expect(json["payments"].map { |p| p["amount"] }).to eq([ 102, 101, 100 ])
    get "/v1/payments", params: { limit: 0 }, headers: auth
    expect(failure).to eq([ 422, "invalid" ])
  end

  describe "webhooks from the provider" do
    def hook(event, secret: Pay.settings.provider_secret, at: Time.now.to_i, body: JSON.generate(event))
      post "/v1/provider/webhooks", params: body, headers: { "Content-Type" => "application/json", "Provider-Signature" => Signature.sign(secret, body, at:) }
    end

    def event(operation, status = "succeeded", id: "pev_1") = { id:, data: { id: "prv_9", key: operation.uid, kind: operation.kind, status:, amount: operation.amount } }

    it "settles what the call left open, once" do
      operation = pay(shop, source: "tok_unsure").operations.first
      3.times { hook(event(operation)) }
      hook(event(operation, id: "pev_2"))
      expect(response).to have_http_status(:no_content)
      expect([ operation.reload.status, balance(shop), ProviderEvent.count ]).to eq([ "succeeded", [ 970, 0 ], 2 ])
      hook(event(operation, "declined", id: "pev_3"))
      expect(discrepancies.map(&:first)).to eq([ "contradiction" ])
      expect(balance(shop)).to eq([ 970, 0 ])
    end

    it "believes only the provider" do
      operation = pay(shop, source: "tok_unsure").operations.first
      hook(event(operation), secret: "guess")
      expect(failure).to eq([ 401, "unauthorized" ])
      hook(event(operation), at: 10.minutes.ago.to_i)
      expect(failure).to eq([ 401, "unauthorized" ])
      post "/v1/provider/webhooks", params: event(operation), as: :json
      expect(failure).to eq([ 401, "unauthorized" ])
      [ "[]", "{", "{}", '{"id":"x","data":{"key":5}}' ].each { |body| hook(nil, body:) || expect(failure).to(eq([ 422, "invalid" ]), body) }
      expect(operation.reload.status).to eq("pending")
    end

    it "reports a charge that we never asked for" do
      hook({ id: "pev_1", data: { id: "prv_9", key: "op_x", kind: "charge", status: "succeeded", amount: 5 } })
      expect([ response.status, discrepancies ]).to eq([ 204, [ [ "unknown_operation", "op_x" ] ] ])
    end
  end

  it "shows admins the books and what doesn't fit" do
    pay(shop)
    provider.close_report(faults: [ "unknown" ])
    Reconcile.run
    get "/v1/admin/audit", headers: admin
    expect(json).to include("ok" => true, "problems" => [], "pending_operations" => 0)
    expect(json["accounts"].sum { |a| a["balance"] }).to eq(0)
    get "/v1/admin/discrepancies", headers: admin
    id = json["discrepancies"].first["id"]
    post "/v1/admin/discrepancies/#{id}/resolve", params: {}, headers: admin, as: :json
    expect(failure).to eq([ 422, "invalid" ])
    post "/v1/admin/discrepancies/#{id}/resolve", params: { note: "their mistake" }, headers: admin, as: :json
    expect(json["note"]).to eq("their mistake")
    post "/v1/admin/discrepancies/#{id}/resolve", params: { note: "again" }, headers: admin, as: :json
    expect(failure).to eq([ 404, "not_found" ])
  end
end
