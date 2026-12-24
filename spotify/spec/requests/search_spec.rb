require "rails_helper"

RSpec.describe "GET /v1/search" do
  before do
    track("Bohemian Rhapsody", artist_name: "Queen")
    track("Hello", artist_name: "Adele").update!(popularity: 5_000)
    track("Hello", artist_name: "Garage Band").update!(popularity: 3)
    track("Sejauh Mata Memandang", artist_name: "Dewa 19", genre: "rock")
    track("100% Pure", artist_name: "Tester")
  end

  def search(q) = get("/v1/search", params: { q: }, headers: auth).then { json }

  it "finds a title with a typo, or by one word of it" do
    expect(search("bohemain rapsody")["tracks"].map { |t| t["title"] }).to eq([ "Bohemian Rhapsody" ])
    expect(search("rhapsody")["tracks"].map { |t| t["title"] }).to eq([ "Bohemian Rhapsody" ])
  end

  it "finds tracks and the artist by the artist's name" do
    result = search("dewa")
    expect(result["tracks"].map { |t| t["title"] }).to eq([ "Sejauh Mata Memandang" ])
    expect(result["artists"].map { |a| a["name"] }).to eq([ "Dewa 19" ])
  end

  it "puts the popular one first among equal matches" do
    expect(search("hello")["tracks"].map { |t| t["artist"] }).to eq([ "Adele", "Garage Band" ])
  end

  it "doesn't let popularity beat a closer match" do
    track("jazz 4.5 song 7", artist_name: "jazz 4.5").update!(popularity: 3)
    track("jazz 4.5 song 10", artist_name: "jazz 4.5").update!(popularity: 30)

    expect(search("jaz 4.5 sng 7")["tracks"].first["title"]).to eq("jazz 4.5 song 7")
  end

  it "treats % and _ as text" do
    expect(search("100%")["tracks"].map { |t| t["title"] }).to eq([ "100% Pure" ])
    expect(search("__")["tracks"]).to eq([])
  end

  it "returns empty lists for nothing, and refuses a query too short or too long" do
    expect(search("zzzzqqqq")).to eq("tracks" => [], "artists" => [])

    search("a")
    expect(failure).to eq([ 422, "invalid" ])
    search("a" * 101)
    expect(failure).to eq([ 422, "invalid" ])
  end
end
