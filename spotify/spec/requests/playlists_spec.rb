require "rails_helper"

RSpec.describe "Playlists" do
  let(:songs) { Array.new(5) { |i| track("Song #{i}", artist_name: "Artist #{i}") } }

  def create(as: "Ana", **attributes)
    post "/v1/playlists", params: { name: "Road trip" }.merge(attributes), headers: auth(as), as: :json
    json
  end

  def add(playlist, song, as: "Ana", **place)
    post "/v1/playlists/#{playlist}/items", params: { track_id: song.id, **place }, headers: auth(as), as: :json
    json
  end

  def titles(playlist, as: "Ana")
    get "/v1/playlists/#{playlist}", headers: auth(as)
    json["items"].map { |item| item.dig("track", "title") }
  end

  it "keeps the order tracks are added and moved in" do
    id = create["id"]
    items = songs.first(3).map { |song| add(id, song)["id"] }
    add(id, songs[3], after: items[0])
    add(id, songs[4], before: items[0])

    expect(titles(id)).to eq([ "Song 4", "Song 0", "Song 3", "Song 1", "Song 2" ])

    patch "/v1/playlists/#{id}/items/#{items[2]}", params: { after: items[0] }, headers: auth, as: :json
    expect(titles(id)).to eq([ "Song 4", "Song 0", "Song 2", "Song 3", "Song 1" ])

    patch "/v1/playlists/#{id}/items/#{items[0]}", params: {}, headers: auth, as: :json
    expect(titles(id)).to eq([ "Song 4", "Song 2", "Song 3", "Song 1", "Song 0" ])
  end

  it "moves the version on with every change and counts the items" do
    id = create["id"]
    first = add(id, songs[0])
    expect(first["version"]).to eq(2)
    add(id, songs[1])
    delete "/v1/playlists/#{id}/items/#{first['id']}", headers: auth

    get "/v1/playlists/#{id}", headers: auth
    expect(json).to include("version" => 4, "items_count" => 1)
  end

  it "keeps both tracks when two collaborators add at the same place at once" do
    id = create(collaborative: true)["id"]
    anchor = add(id, songs[0])["id"]
    post "/v1/playlists/#{id}/collaborators", params: { user_id: user("Budi").id }, headers: auth, as: :json

    ana = user
    budi = user("Budi")
    race(2) { |i| Playlists.new([ ana, budi ][i]).add(id, track_id: songs[i + 1].id, after: anchor) }

    expect(titles(id).first).to eq("Song 0")
    expect(titles(id).drop(1)).to contain_exactly("Song 1", "Song 2")
    get "/v1/playlists/#{id}", headers: auth
    expect(json).to include("items_count" => 3, "version" => 5)
  end

  it "stays in order after the same gap is split many times" do
    stub_const("Rank::MAX_LENGTH", 10) # reached after ~10 splits instead of ~120
    expect_any_instance_of(Playlists).to receive(:respace!).at_least(:once).and_call_original
    id = create["id"]
    low = add(id, songs[0])["id"]
    add(id, songs[1])
    40.times { |i| add(id, songs[2 + i % 3], after: low) }
    last_added = PlaylistItem.order(:id).last

    get "/v1/playlists/#{id}", headers: auth
    expect(json["items"].first.dig("track", "title")).to eq("Song 0")
    expect(json["items"].last.dig("track", "title")).to eq("Song 1")
    # Each add went right after the first item, so the newest is second.
    expect(json["items"].second["id"]).to eq(last_added.id)
    expect(json["items_count"]).to eq(42)
    expect(PlaylistItem.maximum("char_length(rank)")).to be <= 10
  end

  it "stops at 10,000 tracks" do
    stub_const("Playlist::MAX_ITEMS", 2)
    id = create["id"]
    add(id, songs[0])
    add(id, songs[1])
    add(id, songs[2])
    expect(failure).to eq([ 409, "playlist_full" ])
  end

  it "shows a private playlist only to its owner and collaborators" do
    id = create["id"]
    get "/v1/playlists/#{id}", headers: auth("Budi")
    expect(failure).to eq([ 404, "not_found" ])

    add(id, songs[0], as: "Budi")
    expect(failure).to eq([ 404, "not_found" ])

    patch "/v1/playlists/#{id}", params: { public: true }, headers: auth, as: :json
    get "/v1/playlists/#{id}", headers: auth("Budi")
    expect(response).to have_http_status(:ok)
    add(id, songs[0], as: "Budi")
    expect(failure).to eq([ 403, "forbidden" ])
  end

  it "lets collaborators edit items but not the playlist, and leave" do
    id = create(collaborative: true)["id"]
    post "/v1/playlists/#{id}/collaborators", params: { user_id: user("Budi").id }, headers: auth, as: :json

    add(id, songs[0], as: "Budi")
    expect(response).to have_http_status(:created)
    get "/v1/playlists", headers: auth("Budi")
    expect(json["playlists"].map { |p| p["name"] }).to eq([ "Road trip" ])

    patch "/v1/playlists/#{id}", params: { name: "Mine now" }, headers: auth("Budi"), as: :json
    expect(failure).to eq([ 403, "forbidden" ])
    post "/v1/playlists/#{id}/collaborators", params: { user_id: user("Cici").id }, headers: auth("Budi"), as: :json
    expect(failure).to eq([ 403, "forbidden" ])
    delete "/v1/playlists/#{id}/collaborators/#{user('Ana').id}", headers: auth("Budi")
    expect(failure).to eq([ 403, "forbidden" ])

    delete "/v1/playlists/#{id}/collaborators/#{user('Budi').id}", headers: auth("Budi")
    get "/v1/playlists/#{id}", headers: auth("Budi")
    expect(failure).to eq([ 404, "not_found" ])
  end

  it "removes the collaborators when it stops being collaborative" do
    id = create(collaborative: true)["id"]
    post "/v1/playlists/#{id}/collaborators", params: { user_id: user("Budi").id }, headers: auth, as: :json
    patch "/v1/playlists/#{id}", params: { collaborative: false }, headers: auth, as: :json

    expect(json["collaborative"]).to be(false)
    get "/v1/playlists/#{id}", headers: auth("Budi")
    expect(failure).to eq([ 404, "not_found" ])
  end

  it "refuses what doesn't make sense" do
    expect(create(name: " ")).to eq("error" => { "code" => "invalid", "message" => "name is 1 to 100 characters" })
    expect(create(name: "x" * 101).dig("error", "code")).to eq("invalid")
    expect(create(collaborative: true, public: true).dig("error", "code")).to eq("invalid")
    expect(create(collaborative: "yes").dig("error", "code")).to eq("invalid")

    id = create["id"]
    other = create(name: "Other")["id"]
    foreign = add(other, songs[0])["id"]
    mine = add(id, songs[0])["id"]

    expect(add(id, songs[1], after: foreign).dig("error", "code")).to eq("unknown_item")
    expect(add(id, songs[1], after: mine, before: mine).dig("error", "code")).to eq("invalid")
    post "/v1/playlists/#{id}/items", params: { track_id: 999_999 }, headers: auth, as: :json
    expect(failure).to eq([ 422, "unknown_track" ])
    patch "/v1/playlists/#{id}/items/#{mine}", params: { after: mine }, headers: auth, as: :json
    expect(failure).to eq([ 422, "invalid" ])
    post "/v1/playlists/#{id}/collaborators", params: { user_id: user("Budi").id }, headers: auth, as: :json
    expect(failure).to eq([ 409, "not_collaborative" ])
    get "/v1/playlists/#{id}", params: { limit: 101 }, headers: auth
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "pages through the items" do
    id = create["id"]
    songs.each { |song| add(id, song) }

    get "/v1/playlists/#{id}", params: { offset: 3, limit: 2 }, headers: auth
    expect(json["items"].map { |i| i.dig("track", "title") }).to eq([ "Song 3", "Song 4" ])
  end

  it "deletes a playlist with its items, for the owner only" do
    id = create["id"]
    add(id, songs[0])
    delete "/v1/playlists/#{id}", headers: auth("Budi")
    expect(failure).to eq([ 404, "not_found" ])

    delete "/v1/playlists/#{id}", headers: auth
    expect(response).to have_http_status(:no_content)
    expect(PlaylistItem.count).to eq(0)
    get "/v1/playlists", headers: auth
    expect(json).to eq("playlists" => [])
  end
end
