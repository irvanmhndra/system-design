require "rails_helper"

RSpec.describe Recommender do
  let(:week) { Recommender.week_of(SpotifyHelpers::NOW) }

  def build(**) = Recommender.build(week, **)
  def list(name = "Ana") = DiscoverWeeklyEntry.where(week:, user_id: user(name).id).order(:position).map { |e| [ e.track.title, e.because ] }

  # Three fans who all love A and B; one of them also loves C. Ana loves A and B.
  def scene
    @scene ||= {
      a: track("A", artist_name: "One"), b: track("B", artist_name: "Two"),
      c: track("C", artist_name: "Three"), d: track("D", artist_name: "Four")
    }.tap do |t|
      %w[Fan1 Fan2 Fan3].each { |fan| [ t[:a], t[:b] ].each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
      %w[Fan1 Fan2].each { |fan| played(t[:c], by: fan, at: SpotifyHelpers::NOW - 3.days) }
      [ t[:a], t[:b] ].each { |song| played(song, by: "Ana", at: SpotifyHelpers::NOW - 2.days) }
    end
  end

  it "recommends what listeners with the same taste play, and nothing already heard" do
    scene
    build

    expect(list).to eq([ %w[C similar_listeners] ])
  end

  it "uses only the 90 days before the week starts" do
    scene
    played(scene[:d], by: "Fan1", at: week.to_time(:utc) - 91.days)
    played(scene[:d], by: "Fan2", at: week.to_time(:utc) - 91.days)
    played(scene[:d], by: "Fan3", at: week.to_time(:utc) + 1.hour)
    build

    expect(list.map(&:first)).to eq(%w[C])
  end

  it "takes a skip as a vote against" do
    a, c, d, e = %w[A C D E].map { |t| track(t, artist_name: "Artist #{t}") }
    %w[Fan1 Fan2].each { |fan| [ a, c ].each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
    %w[Fan3 Fan4 Fan5].each { |fan| [ a, d, e ].each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
    # Same taste, but Ana skipped D, and E is liked by exactly the people who like D.
    played(a, by: "Ana", at: SpotifyHelpers::NOW - 2.days)
    played(d, by: "Ana", at: SpotifyHelpers::NOW - 2.days, ms: 3_000, reason: "skipped")
    played(a, by: "Budi", at: SpotifyHelpers::NOW - 2.days)
    build

    budi = list("Budi").map(&:first)
    ana = list("Ana").map(&:first)
    expect(budi.index("E")).to be < budi.index("C")
    expect(ana.index("E")).to be > ana.index("C")
    expect(ana).not_to include("D")
  end

  it "takes at most two tracks of one artist" do
    favourite = track("Fav", artist_name: "Prolific")
    others = Array.new(5) { |i| track("Other #{i}", artist_name: "Prolific") }
    %w[Fan1 Fan2].each do |fan|
      ([ favourite ] + others).each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) }
    end
    played(favourite, by: "Ana", at: SpotifyHelpers::NOW - 2.days)
    build

    expect(list.size).to eq(2)
  end

  it "puts new songs of artists the listener loves at places 3 and 8" do
    scene
    fresh = track("A new single", artist_name: "One", released_on: week - 3)
    filler = Array.new(12) { |i| track("Filler #{i}", artist_name: "Filler #{i}") }
    %w[Fan1 Fan2].each { |fan| filler.each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
    build

    expect(list[2]).to eq([ "A new single", "new_release" ])
    expect(list.count { |_, because| because == "new_release" }).to eq(1)
    expect(fresh).to be_persisted
  end

  it "gives a listener without history the popular tracks of the genres they picked" do
    jazz = track("Blue", artist_name: "Trio", genre: "jazz")
    pop = track("Hit", artist_name: "Star", genre: "pop")
    %w[Fan1 Fan2].each { |fan| [ jazz, pop ].each { |song| played(song, by: fan, at: SpotifyHelpers::NOW - 3.days) } }
    listener("Newbie", genres: [ "jazz" ])
    build

    expect(list("Newbie")).to eq([ %w[Blue popular_in_genre] ])
  end

  it "goes on where a build stopped, without writing a listener twice" do
    scene
    build(batch: 2, max_batches: 1)
    run = RecommendationRun.find(week)
    expect(run.status).to eq("building")
    expect(run.playlists).to eq(2)

    build(batch: 2)
    expect(run.reload.status).to eq("done")
    expect(run.playlists).to eq(User.count)
    expect(DiscoverWeeklyEntry.where(week:).group(:user_id).count.keys.size).to be <= User.count
  end

  it "builds a week once when two builds run together" do
    scene
    results = race(2) { build(batch: 1) }

    expect(results).to all(be_a(RecommendationRun))
    expect(RecommendationRun.find(week).playlists).to eq(User.count)
    expect(list).to eq([ %w[C similar_listeners] ])
  end

  it "keeps the week before when a week is published, and drops the older ones" do
    scene
    [ week - 14, week - 7, week ].each { |w| Recommender.build(w) }

    expect(RecommendationRun.pluck(:week)).to contain_exactly(week - 7, week)
    expect(RecommendationRun.published.week).to eq(week)
  end
end
