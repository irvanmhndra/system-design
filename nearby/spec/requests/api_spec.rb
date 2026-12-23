require "rails_helper"

RSpec.describe "API", type: :request do
  def json = JSON.parse(response.body)
  def as(token) = { "Authorization" => "Bearer #{token}" }
  def join(role, name)
    post "/v1/#{role}s", params: { name: }, as: :json
    expect(response).to have_http_status(:created)
    json["token"]
  end

  def here(token, north = 0, east = 0, **more)
    @number = (@number || 0) + 1
    lat, lng = Geo.move(*NearbyHelpers::HERE, north, east)
    put "/v1/driver/location", params: { lat:, lng:, number: @number, **more }, headers: as(token), as: :json
    json
  end

  def order(token, **more) = post("/v1/trips", params: { pickup: { lat: -6.2, lng: 106.8 }, dropoff: { lat: -6.21, lng: 106.81 }, **more }, headers: as(token), as: :json)
  def say(token, id, what) = post("/v1/trips/#{id}/#{what}", headers: as(token)) && response.status

  it "brings a rider and a driver together, and tells each what they need" do
    ann, dan = join("rider", "Ann"), join("driver", "Dan")
    expect(here(dan, 400)).to eq("recorded" => true, "trip" => nil)
    order(ann)
    expect(response).to have_http_status(:created)
    id = json["id"]
    expect(json).to include("status" => "searching", "driver" => nil)
    order(ann)
    expect([ response.status, json["id"] ]).to eq([ 200, id ])

    Matcher.tick
    get "/v1/trips/#{id}", headers: as(ann)
    expect(json).to include("status" => "offered", "driver" => nil) # nobody has said yes
    offer = here(dan, 400)["trip"]
    expect(offer).to include("id" => id, "status" => "offered", "pickup_meters" => 400, "rider" => nil, "offer_expires_at" => be_present)

    expect(say(dan, id, "accept")).to eq(200)
    expect(json["rider"]).to eq("name" => "Ann")
    here(dan, 200)
    get "/v1/nearby", params: { lat: -6.2, lng: 106.8 }, headers: as(ann)
    expect(json["drivers"]).to eq([]) # Dan is busy
    get "/v1/trips/#{id}", headers: as(ann)
    expect(json["driver"]).to match("name" => "Dan", "location" => { "lat" => be_within(0.0001).of(-6.1982), "lng" => 106.8, "seconds_ago" => be_between(0, 1) })
    expect(say(ann, id, "start")).to eq(403)
    expect(say(dan, id, "start")).to eq(200)
    expect(say(ann, id, "cancel")).to eq(409)
    expect(say(dan, id, "complete")).to eq(200)
    get "/v1/trips/#{id}", headers: as(ann)
    expect(json).to include("status" => "completed", "driver" => nil) # where they go now is their business
    expect(here(dan)["trip"]).to be_nil
  end

  it "keeps other people's trips to themselves" do
    ann, dan, eve, max = join("rider", "Ann"), join("driver", "Dan"), join("rider", "Eve"), join("driver", "Max")
    here(dan)
    order(ann)
    id = json["id"]
    Matcher.tick
    get "/v1/trips/#{id}", headers: as(eve)
    expect(response).to have_http_status(:not_found)
    get "/v1/trips/#{id}", headers: as(max)
    expect(response).to have_http_status(:not_found)
    expect([ say(eve, id, "cancel"), say(max, id, "accept"), say(max, id, "decline"), say(max, id, "start"), say(max, id, "complete") ]).to all(eq(404))
    expect(say(dan, id, "decline")).to eq(204)
    get "/v1/trips/#{id}", headers: as(dan)
    expect(response).to have_http_status(:not_found)
  end

  it "shows cars on the map, but not whose or where exactly" do
    ann, dan = join("rider", "Ann"), join("driver", "Dan")
    here(dan, 123, 456)
    get "/v1/nearby", params: { lat: -6.2, lng: 106.8 }, headers: as(ann)
    expect(json).to eq("drivers" => [ { "lat" => -6.199, "lng" => 106.804 } ])
    get "/v1/nearby", params: { lat: -6.2, lng: 106.8 }, headers: as(dan)
    expect(response).to have_http_status(:forbidden)
    @number += 1
    post "/v1/driver/offline", params: { lat: -6.2, lng: 106.8, number: @number }, headers: as(dan), as: :json
    get "/v1/nearby", params: { lat: -6.2, lng: 106.8 }, headers: as(ann)
    expect(json).to eq("drivers" => [])
  end

  it "refuses nonsense" do
    ann, dan = join("rider", "Ann"), join("driver", "Dan")
    [ { lat: "1" }, { lat: 86 }, { lng: 181 }, { lat: nil }, { number: 0 }, { number: 1.5 }, { number: "5" }, { number: 2**60 } ].each do |bad|
      here(dan, **bad)
      expect(response).to have_http_status(:unprocessable_content), bad.to_s
    end
    [ { pickup: nil }, { pickup: 5 }, { dropoff: {} }, { pickup: { lat: [ 1 ], lng: 2 } }, { dropoff: [ 1, 2 ] } ].each do |bad|
      order(ann, **bad)
      expect(response).to have_http_status(:unprocessable_content), bad.to_s
    end
    [ {}, { lat: "x", lng: 1 }, { lat: [ 1 ], lng: 1 }, { lat: "NaN", lng: 1 }, { lat: "1e999", lng: 1 } ].each do |bad|
      get "/v1/nearby", params: bad, headers: as(ann)
      expect(response).to have_http_status(:unprocessable_content), bad.to_s
    end
    [ nil, "", " ", "x" * 51, 5, "a\0b" ].each do |name|
      post "/v1/riders", params: { name: }, as: :json
      expect(response).to have_http_status(:unprocessable_content), name.inspect
    end
    post "/v1/riders", params: { name: "Eve", role: "driver" }, as: :json
    expect(json["role"]).to eq("rider")
    [ nil, "Bearer x", "Bearer \xff", "Bearer tk_#{'0' * 40}" ].each do |header|
      get "/v1/trips/1", headers: { "Authorization" => header }.compact
      expect(response).to have_http_status(:unauthorized)
    end
    get "/v1/trips/999999999999999999", headers: as(ann)
    expect(response).to have_http_status(:not_found)
  end

  it "goes on with trips while Redis is away" do
    ann, dan = join("rider", "Ann"), join("driver", "Dan")
    here(dan)
    order(ann)
    id = json["id"]
    Matcher.tick
    Nearby.settings.redis_url = "redis://127.0.0.1:1/0"
    expect(here(dan)).to match("recorded" => false, "trip" => include("id" => id))
    expect(say(dan, id, "accept")).to eq(200)
    get "/v1/trips/#{id}", headers: as(ann)
    expect(json["driver"]).to eq("name" => "Dan", "location" => nil)
    expect([ say(dan, id, "start"), say(dan, id, "complete") ]).to eq([ 200, 200 ])
    get "/v1/nearby", params: { lat: -6.2, lng: 106.8 }, headers: as(ann)
    expect([ response.status, response.headers["Retry-After"] ]).to eq([ 503, "1" ])
    order(ann)
    expect(response).to have_http_status(:created)
  end

  it "shows the demo's map only in the demo" do
    dan = join("driver", "Dan")
    here(dan, 700)
    get "/v1/demo/world"
    expect(response).to have_http_status(:not_found)
    Nearby.settings.demo = true
    get "/v1/demo/world"
    expect(json).to include("drivers" => [ include("free" => true) ], "trips" => [])
    get "/v1/demo/search", params: { lat: -6.2, lng: 106.8 }
    expect(json["drivers"]).to match([ include("meters" => 700) ])
    expect(json["circles"].size).to eq(5) # 500 m, 1, 2, 4 and 8 km
  end
end
