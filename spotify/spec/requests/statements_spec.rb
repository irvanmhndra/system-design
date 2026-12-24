require "rails_helper"

RSpec.describe "Statements" do
  around do |example|
    ENV["ADMIN_TOKEN"] = "admin-secret"
    example.run
  ensure
    ENV.delete("ADMIN_TOKEN")
  end

  let(:admin) { { "Authorization" => "Bearer admin-secret" } }

  before do
    played(track("Hit", artist_name: "Star", holder_name: "Big Label"), at: Time.utc(2026, 11, 3), times: 3)
    Royalties.settle(Date.new(2026, 11, 1))
  end

  it "lists the statements without their lines" do
    get "/v1/statements", headers: admin

    expect(json["statements"]).to eq([
      { "month" => "2026-11", "subscribers" => 1, "pool_idr" => 38_493, "streams" => 3, "late_streams" => 0, "not_counted" => {} }
    ])
  end

  it "shows one month per rights holder" do
    get "/v1/statements/2026-11", headers: admin

    expect(json["lines"]).to eq([ { "rights_holder" => "Big Label", "streams" => 3, "amount_idr" => 38_493, "user_centric_idr" => 38_493 } ])
  end

  it "404s for a month not settled and refuses a month that isn't one" do
    get "/v1/statements/2026-10", headers: admin
    expect(failure).to eq([ 404, "not_found" ])

    get "/v1/statements/2026-13", headers: admin
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "is not for listeners, and closed when no admin token is set" do
    get "/v1/statements", headers: auth
    expect(failure).to eq([ 401, "unauthorized" ])

    ENV.delete("ADMIN_TOKEN")
    get "/v1/statements", headers: { "Authorization" => "Bearer " }
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
