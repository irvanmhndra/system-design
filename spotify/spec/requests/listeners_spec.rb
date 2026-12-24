require "rails_helper"

RSpec.describe "Listener endpoints" do
  describe "GET /v1/me" do
    it "counts this month's streams only" do
      song = track
      played(song, at: SpotifyHelpers::NOW - 1.hour)
      played(song, at: SpotifyHelpers::NOW - 2.hours, ms: 10_000, reason: "skipped")
      played(song, at: SpotifyHelpers::NOW.beginning_of_month - 1.minute)

      get "/v1/me", headers: auth
      expect(json).to include("name" => "Ana", "streams_this_month" => 1)
    end

    it "needs a token" do
      get "/v1/me"
      expect(failure).to eq([ 401, "unauthorized" ])
    end
  end

  describe "GET /v1/me/discover-weekly" do
    it "is empty before the first build" do
      get "/v1/me/discover-weekly", headers: auth
      expect(json).to eq("week" => nil, "tracks" => [])
    end

    it "shows the newest finished week, not one still building" do
      a = track("A", artist_name: "One")
      b = track("B", artist_name: "Two")
      %w[Fan1 Fan2].each { |fan| [ a, b ].each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
      played(a, at: SpotifyHelpers::NOW - 2.days)
      Recommender.build(Date.new(2026, 12, 14))
      RecommendationRun.create!(week: Date.new(2026, 12, 21))

      get "/v1/me/discover-weekly", headers: auth
      expect(json["week"]).to eq("2026-12-14")
      expect(json["tracks"]).to eq([
        { "id" => b.id, "title" => "B", "artist" => "Two", "genre" => "pop", "duration_ms" => 200_000,
          "released_on" => "2025-01-01", "because" => "similar_listeners" }
      ])
    end

    it "gives a listener who signed up after the build popular tracks of their genres" do
      jazz = track("Blue", artist_name: "Trio", genre: "jazz")
      %w[Fan1 Fan2].each { |fan| played(jazz, by: fan, at: SpotifyHelpers::NOW - 3.days) }
      Recommender.build(Date.new(2026, 12, 14))
      listener("Late", genres: [ "jazz" ], created_at: SpotifyHelpers::NOW)

      get "/v1/me/discover-weekly", headers: auth("Late")
      expect(json["tracks"].map { |t| [ t["title"], t["because"] ] }).to eq([ %w[Blue popular_in_genre] ])
    end

    it "gives a listener who has heard everything an empty list, not popular tracks they know" do
      hit = track("Hit")
      %w[Fan1 Fan2].each { |fan| played(hit, by: fan, at: SpotifyHelpers::NOW - 3.days) }
      played(hit, at: SpotifyHelpers::NOW - 2.days)
      Recommender.build(Date.new(2026, 12, 14))

      get "/v1/me/discover-weekly", headers: auth
      expect(json).to eq("week" => "2026-12-14", "tracks" => [])
    end
  end

  describe "GET /v1/tracks/:id" do
    it "shows a track and 404s for one that doesn't exist" do
      song = track
      get "/v1/tracks/#{song.id}", headers: auth
      expect(json).to include("title" => "Song", "artist" => "Artist")

      get "/v1/tracks/999999", headers: auth
      expect(failure).to eq([ 404, "not_found" ])

      get "/v1/tracks/abc", headers: auth
      expect(failure).to eq([ 404, "not_found" ])
    end
  end
end
