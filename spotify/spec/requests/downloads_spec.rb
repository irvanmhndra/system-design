require "rails_helper"

RSpec.describe "Offline downloads" do
  let(:songs) { Array.new(3) { |i| track("Song #{i}", artist_name: "Artist #{i}").tap { |t| Audio.store!(t, 160, "x" * 100) } } }

  def download(device, ids, as: "Ana", quality: nil)
    post "/v1/devices/#{device}/downloads", params: { track_ids: ids, quality: }.compact, headers: auth(as), as: :json
  end

  def check_in(device, as: "Ana") = post("/v1/devices/#{device}/check-in", headers: auth(as))

  it "gives a licence for 30 days and a link valid for 6 hours" do
    download("phone", songs.map(&:id))

    expect(json["downloads"].size).to eq(3)
    expect(json["downloads"].first).to include(
      "track_id" => songs.first.id, "kbps" => 160, "bytes" => 100,
      "license_expires_at" => (SpotifyHelpers::NOW + 30.days).iso8601,
      "expires_at" => (SpotifyHelpers::NOW + 6.hours).iso8601
    )
    get json["downloads"].first["url"]
    expect(response.body).to eq("x" * 100)
  end

  it "renews every licence of a device that comes online, and lists the ones that ran out" do
    download("phone", [ songs[0].id ])
    travel 20.days
    download("phone", [ songs[1].id ])
    travel 15.days # songs[0] ran out 5 days ago, songs[1] still has 15

    check_in("phone")
    expect(json).to eq("renewed" => 1, "removed" => [ songs[0].id ], "expires_at" => (Time.current + 30.days).iso8601)
    expect(OfflineLicense.pluck(:track_id)).to eq([ songs[1].id ])
  end

  it "allows five devices with downloads, and a sixth once one is removed" do
    %w[d1 d2 d3 d4 d5].each { |device| download(device, [ songs[0].id ]) }
    download("d6", [ songs[0].id ])
    expect(failure).to eq([ 409, "too_many_devices" ])

    # One of the five may still download more.
    download("d1", [ songs[1].id ])
    expect(response).to have_http_status(:ok)

    delete "/v1/devices/d2", headers: auth
    expect(response).to have_http_status(:no_content)
    download("d6", [ songs[0].id ])
    expect(response).to have_http_status(:ok)
  end

  it "doesn't count devices whose downloads all expired" do
    %w[d1 d2 d3 d4 d5].each { |device| download(device, [ songs[0].id ]) }
    travel 31.days

    download("d6", [ songs[0].id ])
    expect(response).to have_http_status(:ok)
  end

  it "lets only one of two new devices take the fifth place at the same time" do
    %w[d1 d2 d3 d4].each { |device| download(device, [ songs[0].id ]) }
    ana = user
    results = race(2) { |i| Offline.download(ana, "new#{i}", [ songs[0].id ], "normal") }

    expect(results.count { |r| r.is_a?(Array) }).to eq(1)
    expect(results.count { |r| r.is_a?(AppError) && r.code == "too_many_devices" }).to eq(1)
    expect(OfflineLicense.distinct.count(:device_id)).to eq(5)
  end

  it "keeps at most 10,000 tracks on a device" do
    stub_const("OfflineLicense::MAX_TRACKS", 2)
    download("phone", songs.first(2).map(&:id))
    download("phone", [ songs[2].id ])
    expect(failure).to eq([ 409, "too_many_tracks" ])

    # Downloading again what is already there is a renewal, not more tracks.
    download("phone", songs.first(2).map(&:id))
    expect(response).to have_http_status(:ok)

    delete "/v1/devices/phone/downloads/#{songs[0].id}", headers: auth
    download("phone", [ songs[2].id ])
    expect(response).to have_http_status(:ok)
  end

  it "refuses unknown tracks, tracks without audio and bad device ids, storing nothing" do
    download("phone", [ songs[0].id, 999_999 ])
    expect(failure).to eq([ 422, "unknown_track" ])

    download("phone", [ songs[0].id, track("No audio").id ])
    expect(failure).to eq([ 404, "no_audio" ])

    download("phone", [])
    expect(failure).to eq([ 422, "invalid" ])

    download("has%20space", [ songs[0].id ])
    expect(failure).to eq([ 422, "invalid" ])
    expect(OfflineLicense.count).to eq(0)
  end

  it "keeps one listener's devices apart from another's" do
    download("phone", [ songs[0].id ], as: "Ana")
    download("phone", [ songs[1].id ], as: "Budi")
    delete "/v1/devices/phone", headers: auth("Budi")

    expect(OfflineLicense.pluck(:user_id, :track_id)).to eq([ [ user("Ana").id, songs[0].id ] ])
  end
end
