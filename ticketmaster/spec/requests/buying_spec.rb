require "rails_helper"

RSpec.describe "Buying tickets" do
  def enter(as: ana) = api_post("/v1/events/#{event.id}/queue", as:)
  def order(as: ana, **body) = api_post("/v1/events/#{event.id}/orders", body, as:)

  it "goes from the line to paid tickets" do
    enter
    expect(json).to include("status" => "inside", "place" => nil)
    order(section: "A", quantity: 2)
    expect(response).to have_http_status(:created)
    expect(json).to include("status" => "pending", "total_cents" => 2000)
    expect(json["seats"].pluck("number").each_cons(2).all? { |a, b| b == a + 1 }).to be(true)
    id = json["id"]

    api_post "/v1/orders/#{id}/pay", { card: "tok_visa" }
    expect(json["status"]).to eq("paid")
    api_post "/v1/orders/#{id}/pay", { card: "tok_visa" }
    expect(response).to have_http_status(:ok)
    expect(FakeCharge.count).to eq(1)

    api_get "/v1/orders"
    expect(json["orders"].pluck("id")).to eq([ id ])
    api_get "/v1/orders/#{id}", as: budi
    expect(response).to have_http_status(:not_found)
  end

  it "has people ask again before a call for them would run out" do
    event.update!(on_sale_at: 1.minute.from_now)
    enter
    expect(json["ask_again_in"]).to be <= WaitingRoom::SHOW_UP_WITHIN - 10
  end

  it "refuses text that Postgres can't take" do
    enter
    order(section: "A\0", quantity: 1)
    expect(failure).to eq([ 422, "invalid_body" ])
  end

  it "doesn't let anyone skip the line" do
    order(section: "A", quantity: 1)
    expect(failure).to eq([ 403, "not_your_turn" ])
    api_get "/v1/events/#{event.id}/queue"
    expect(failure).to eq([ 404, "not_in_line" ])
  end

  it "gives the turn back after paying" do
    enter
    order(section: "A", quantity: 1)
    api_post "/v1/orders/#{json["id"]}/pay", { card: "tok_visa" }
    order(section: "A", quantity: 1)
    expect(failure).to eq([ 403, "not_your_turn" ])
  end

  it "says no in a way a client can act on" do
    enter
    order(section: "A", quantity: 5)
    expect(failure).to eq([ 422, "limit_reached" ])
    order(seat_ids: "1")
    expect(failure).to eq([ 422, "invalid_body" ])
    order(section: "Z", quantity: 1)
    expect(failure).to eq([ 409, "sold_out" ])
    order(seat_ids: [ 0 ])
    expect(failure).to eq([ 409, "seats_taken" ])
    order(seat_ids: [ seats.first.id ])
    id = json["id"]
    order(seat_ids: [ seats.last.id ])
    expect(failure).to eq([ 409, "order_open" ])
    api_post "/v1/orders/#{id}/pay", { card: 5 }
    expect(failure).to eq([ 422, "invalid_body" ])
    api_post "/v1/orders/#{id}/pay", { card: "tok_declined" }
    expect(failure).to eq([ 422, "card_declined" ])
    api_post "/v1/orders/#{id}/pay", { card: "tok_timeout" }
    expect([ response.status, json["status"] ]).to eq([ 202, "paying" ])
    api_post "/v1/orders/#{id}/pay", { card: "tok_visa" }
    expect(failure).to eq([ 409, "payment_running" ])
    api_delete "/v1/orders/#{id}"
    expect(failure).to eq([ 409, "not_open" ])
  end

  it "frees the seats of a cancelled order" do
    enter
    order(seat_ids: [ seats.first.id ])
    api_delete "/v1/orders/#{json["id"]}"
    expect(response).to have_http_status(:no_content)
    expect(Seat.free.count).to eq(10)
  end

  it "shows events and a seat map without a token" do
    hold(seats.first)
    get "/v1/events"
    expect(json["events"].pluck("name")).to eq([ "Jazz" ])
    get "/v1/events/#{event.id}"
    expect(json["max_per_user"]).to eq(4)
    get "/v1/events/#{event.id}/seats"
    expect(json["sections"].first).to include("name" => "A", "free" => 9)
    expect(json["sections"].first["rows"].first["seats"].first).to eq([ seats.first.id, 1, 0 ])
    get "/v1/orders"
    expect(response).to have_http_status(:unauthorized)
  end

  it "rebuilds the seat map once a second, by one caller" do
    SeatMap.json(event)
    hold(seats.first)
    expect(JSON.parse(SeatMap.json(event))["sections"].first["free"]).to eq(10) # still fresh
    Sidekiq.redis { |redis| redis.call("DEL", "seatmap:#{event.id}:fresh") }
    builds = Queue.new
    allow(SeatMap).to receive(:build).and_wrap_original { |original, *args| builds << 1 && sleep(0.1) && original.call(*args) }
    race(5) { SeatMap.json(event) }
    expect(builds.size).to eq(1)
    expect(JSON.parse(SeatMap.json(event))["sections"].first["free"]).to eq(9)
  end
end
