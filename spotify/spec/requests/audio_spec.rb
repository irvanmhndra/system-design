require "rails_helper"

RSpec.describe "Audio" do
  let(:song) { track }
  let(:bytes) { (0..255).map(&:chr).join * 4 } # 1,024 bytes, each position knowable

  before do
    Audio.store!(song, 96, "low" * 10)
    Audio.store!(song, 160, bytes)
  end

  def stream(quality = nil) = get("/v1/tracks/#{song.id}/stream", params: { quality: }.compact, headers: auth)
  def fetch(url, range = nil) = get(url, headers: range ? { "Range" => range } : {})

  it "links to the quality asked for, or the best one below it" do
    stream
    expect(json).to include("kbps" => 160, "bytes" => 1_024)
    expect(json["expires_at"]).to eq((SpotifyHelpers::NOW + 1.hour).iso8601)

    stream("high")
    expect(json["kbps"]).to eq(160)

    stream("low")
    expect(json["kbps"]).to eq(96)

    stream("lossless")
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "404s for a track without audio" do
    get "/v1/tracks/#{track('Silent').id}/stream", headers: auth
    expect(failure).to eq([ 404, "no_audio" ])
  end

  it "serves the whole file, and the parts a player asks for" do
    stream
    url = json["url"]

    fetch(url)
    expect(response).to have_http_status(:ok)
    expect(response.body.b).to eq(bytes.b)
    expect(response.headers["Accept-Ranges"]).to eq("bytes")

    fetch(url, "bytes=10-19")
    expect(response).to have_http_status(:partial_content)
    expect(response.body.bytes).to eq((10..19).to_a)
    expect(response.headers["Content-Range"]).to eq("bytes 10-19/1024")

    fetch(url, "bytes=1000-")
    expect(response.body.bytesize).to eq(24)

    fetch(url, "bytes=-4")
    expect(response.body.bytes).to eq([ 252, 253, 254, 255 ])
    expect(response.headers["Content-Range"]).to eq("bytes 1020-1023/1024")

    fetch(url, "bytes=1000-5000")
    expect(response.headers["Content-Range"]).to eq("bytes 1000-1023/1024")
  end

  it "answers 416 for a range outside the file" do
    stream
    url = json["url"]
    [ "bytes=1024-", "bytes=20-10", "bytes=-0", "bytes=0-1,5-9", "items=0-1" ].each do |range|
      fetch(url, range)
      expect(response).to have_http_status(:range_not_satisfiable), range
      expect(response.headers["Content-Range"]).to eq("bytes */1024")
    end
  end

  it "refuses a link that was changed or has expired" do
    stream
    url = json["url"]

    fetch(url.sub(/sig=\h/) { |s| s.end_with?("0") ? s.chop + "1" : s.chop + "0" })
    expect(failure).to eq([ 403, "forbidden" ])

    fetch(url.sub(%r{/audio/\d+/}, "/audio/999/"))
    expect(failure).to eq([ 403, "forbidden" ])

    travel 61.minutes
    fetch(url)
    expect(failure).to eq([ 403, "forbidden" ])
  end

  it "keeps a replaced file for whoever has a link, and sweeps it once no link can be valid" do
    stream
    url = json["url"]
    Audio.store!(song, 160, "new master")

    fetch(url)
    expect(response.body.b).to eq(bytes.b)
    stream
    fetch(json["url"])
    expect(response.body).to eq("new master")

    # Files carry the real clock; the spec's clock is frozen.
    File.utime(SpotifyHelpers::NOW, SpotifyHelpers::NOW, *Dir[Audio.root.join("*/*").to_s])
    expect(Audio.sweep!).to eq(0)
    expect(Audio.sweep!(now: 7.hours.from_now)).to eq(1)
    travel 30.minutes
    fetch(url)
    expect(response).to have_http_status(:not_found)
  end
end
