module SpotifyHelpers
  # A Monday, so weeks and months in specs are easy to read.
  NOW = Time.utc(2026, 12, 14, 12)

  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]

  def holder(name = "Label A") = RightsHolder.find_or_create_by!(name:)

  def artist(name = "Artist", holder_name: "Label A", genre: "pop")
    Artist.find_by(name:) || Artist.create!(name:, genre:, rights_holder: holder(holder_name))
  end

  def track(title = "Song", artist_name: "Artist", holder_name: "Label A", genre: "pop", duration_ms: 200_000, released_on: Date.new(2025, 1, 1))
    Track.create!(title:, artist: artist(artist_name, holder_name:, genre:), genre:, duration_ms:, released_on:)
  end

  def listener(name = "Ana", genres: [], created_at: NOW - 1.year)
    @listeners ||= {}
    @listeners[name] ||= User.create_with_token!(name:, genres:, created_at:, updated_at: created_at)
  end

  def user(name = "Ana") = listener(name).first
  def auth(name = "Ana") = { "Authorization" => "Bearer #{listener(name).last}" }

  def item(track, at: NOW - 1.hour, ms: 60_000, reason: "finished", id: SecureRandom.uuid)
    { "id" => id, "track_id" => track.id, "started_at" => at.iso8601(3), "ms_played" => ms, "reason" => reason }
  end

  # Stores plays as if the app had sent them, without the HTTP request.
  def played(track, by: "Ana", at: NOW - 1.hour, ms: 60_000, reason: "finished", times: 1, every: 1.minute)
    Play.insert_all!(Array.new(times) do |i|
      { user_id: user(by).id, event_id: SecureRandom.uuid, track_id: track.id, started_at: at + (i * every), ms_played: ms, reason: }
    end)
  end

  # Runs the block in N threads released at the same moment, each with its own connection.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          yield index
        rescue StandardError => e
          e
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure do |config|
  config.include SpotifyHelpers
  config.before { travel_to(SpotifyHelpers::NOW) }
  config.after { travel_back }
end
