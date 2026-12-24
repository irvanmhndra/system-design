require "rails_helper"

RSpec.describe "POST /v1/plays" do
  let(:song) { track }

  def send_plays(plays, as: "Ana") = post("/v1/plays", params: { plays: }, headers: auth(as), as: :json)

  it "stores a batch and says what happened" do
    send_plays([ item(song), item(song, ms: 5_000, reason: "skipped") ])

    expect(response).to have_http_status(:ok)
    expect(json).to eq("accepted" => 2, "duplicates" => 0, "rejected" => [])
    expect(user.plays.pluck(:ms_played, :reason)).to contain_exactly([ 60_000, "finished" ], [ 5_000, "skipped" ])
  end

  it "stores a batch sent twice once: the second answer is all duplicates" do
    batch = [ item(song), item(song) ]
    send_plays(batch)
    send_plays(batch)

    expect(json).to eq("accepted" => 0, "duplicates" => 2, "rejected" => [])
    expect(Play.count).to eq(2)
  end

  it "keeps the first of two plays with the same id in one batch" do
    id = SecureRandom.uuid
    send_plays([ item(song, id:, ms: 40_000), item(song, id: id.upcase, ms: 90_000) ])

    expect(json).to include("accepted" => 1, "duplicates" => 1)
    expect(Play.pluck(:ms_played)).to eq([ 40_000 ])
  end

  it "stores one play when the same batch arrives on two connections at once" do
    batch = Array.new(20) { item(song) }
    ana = user
    results = race(2) { PlayIngest.call(ana, batch) }

    expect(results.sum(&:accepted)).to eq(20)
    expect(results.sum(&:duplicates)).to eq(20)
    expect(Play.count).to eq(20)
  end

  it "lets two listeners use the same play id" do
    id = SecureRandom.uuid
    send_plays([ item(song, id:) ], as: "Ana")
    send_plays([ item(song, id:) ], as: "Budi")

    expect(Play.count).to eq(2)
  end

  it "takes an offline play up to 30 days old, and refuses older ones and ones from the future" do
    send_plays([
      item(song, at: 29.days.ago),
      item(song, at: 31.days.ago),
      item(song, at: 2.minutes.from_now),
      item(song, at: 10.minutes.from_now)
    ])

    expect(json["accepted"]).to eq(2)
    expect(json["rejected"]).to eq([ { "index" => 1, "code" => "too_old" }, { "index" => 3, "code" => "in_the_future" } ])
  end

  it "rejects the bad plays of a batch and stores the rest" do
    good = item(song)
    send_plays([
      good,
      item(song).merge("id" => "not-a-uuid"),
      item(song).merge("track_id" => 999_999),
      item(song).merge("track_id" => "1"),
      item(song).merge("started_at" => "yesterday"),
      item(song).merge("started_at" => "2026-13-45T99:00:00Z"),
      item(song, ms: song.duration_ms * 3),
      item(song, ms: -1),
      item(song).merge("ms_played" => 1.5),
      item(song, reason: "paused"),
      "a string"
    ])

    expect(json["accepted"]).to eq(1)
    expect(json["rejected"].map { |r| r["code"] }).to eq(%w[
      invalid_id unknown_track unknown_track invalid_time invalid_time invalid_ms_played invalid_ms_played
      invalid_ms_played invalid_reason invalid
    ])
    expect(Play.pluck(:event_id)).to eq([ good["id"] ])
  end

  it "refuses an empty batch, a huge one, and a body that isn't a list" do
    send_plays([])
    expect(failure).to eq([ 422, "invalid" ])

    send_plays(Array.new(501) { item(song) })
    expect(failure).to eq([ 422, "invalid" ])

    post "/v1/plays", params: { plays: "all of them" }, headers: auth, as: :json
    expect(failure).to eq([ 422, "invalid" ])

    post "/v1/plays", params: "{not json", headers: auth.merge("Content-Type" => "application/json")
    expect(failure).to eq([ 400, "invalid" ])
    expect(Play.count).to eq(0)
  end

  it "needs a listener's token" do
    post "/v1/plays", params: { plays: [ item(song) ] }, as: :json
    expect(failure).to eq([ 401, "unauthorized" ])

    post "/v1/plays", params: { plays: [ item(song) ] }, headers: { "Authorization" => "Bearer nope" }, as: :json
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
