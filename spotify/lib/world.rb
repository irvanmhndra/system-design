# A made-up music world with known tastes, so that recommendations can be
# measured and not only looked at.
#
# Genres are split into scenes (small communities: the tracks people of one
# scene play). Every listener belongs to one or two scenes and mostly plays
# those, the popular tracks of a scene more than the rest, and now and then
# something popular from anywhere, which they often skip. Nobody tells the
# recommender about scenes: it has to find them in the plays.
#
# Also in it: heavy listeners, one fan who loops a song all day, and a few
# accounts that stream one track around the clock (a stream farm).
class World
  GENRES = %w[pop rock hip-hop dangdut jazz electronic indie k-pop].freeze
  SCENES_PER_GENRE = 4
  ARTISTS_PER_SCENE = 6
  TRACKS_PER_ARTIST = 10
  HOLDERS = 10
  EXPLORE = 0.15
  HEAVY = 0.05

  Scene = Data.define(:genre, :tracks, :weights)
  Listener = Data.define(:id, :index, :scenes, :plays_per_week)

  attr_reader :scenes, :listeners, :farm_track, :loop_listener, :farm_listeners, :tracks

  def self.create!(...) = new(...).tap(&:create!)

  def initialize(listeners: 2_000, weeks: 10, now: Time.current, seed: 42, plays_per_week: 25, farms: 3)
    @size = listeners
    @weeks = weeks
    @now = now
    @random = Random.new(seed)
    @plays_per_week = plays_per_week
    @farms = farms
  end

  def create!
    catalog!
    listeners!
    history!(@now - @weeks.weeks, @now)
    self
  end

  # Plays for [from, to), as each listener would have played them.
  def history!(from, to)
    rows = []
    flush = -> { Play.insert_all!(rows) if rows.any?; rows.clear }
    days = ((to - from) / 1.day).floor
    @listeners.each do |listener|
      next if listener.id == @loop_listener || @farm_listeners.include?(listener.id)

      count = poisson(listener.plays_per_week * days / 7.0)
      count.times { rows << play(listener, from + @random.rand(to - from)) }
      flush.() if rows.size >= 10_000
    end
    farm_and_loop(from, days, rows, flush)
    flush.()
  end

  # Where a listener's next new track most likely comes from: their scenes.
  def scenes_of(user_id) = @listeners.find { |l| l.id == user_id }.scenes

  def scene_of(track_id) = @scene_by_track[track_id]

  private

  def catalog!
    holders = Array.new(HOLDERS) { |i| RightsHolder.create!(name: "Label #{i + 1}") }
    @scenes = []
    @scene_by_track = {}
    @tracks = {}
    GENRES.each do |genre|
      SCENES_PER_GENRE.times do |s|
        ids = []
        ARTISTS_PER_SCENE.times do |a|
          artist = Artist.create!(rights_holder: holders[@random.rand(HOLDERS)], name: "#{genre} #{s + 1}.#{a + 1}", genre:)
          rows = Array.new(TRACKS_PER_ARTIST) do |t|
            { artist_id: artist.id, title: "#{artist.name} song #{t + 1}", genre:, duration_ms: 150_000 + @random.rand(150_000),
              released_on: (@now - 30.days - @random.rand(1_000).days).to_date }
          end
          # One artist in five has a new song, out this week or last.
          if @random.rand < 0.2
            rows << { artist_id: artist.id, title: "#{artist.name} new single", genre:, duration_ms: 200_000,
                      released_on: (@now - (1 + @random.rand(9)).days).to_date }
          end
          Track.insert_all!(rows, returning: %i[id duration_ms]).rows.each do |id, duration|
            ids << id
            @tracks[id] = duration
          end
        end
        # Popular tracks get most plays (Zipf): the first of a scene ~1/1, the tenth ~1/10.
        shuffled = ids.shuffle(random: @random)
        weights = shuffled.each_with_index.map { |_, rank| 1.0 / (rank + 1) }
        scene = Scene.new(genre:, tracks: shuffled, weights: cumulative(weights))
        @scenes << scene
        shuffled.each { |id| @scene_by_track[id] = scene }
      end
    end
    everything = @scenes.flat_map(&:tracks)
    @global = Scene.new(genre: nil, tracks: everything, weights: cumulative(everything.each_with_index.map { |_, r| 1.0 / (r + 1) }))
    @farm_track = Track.create!(artist: Artist.create!(rights_holder: holders.last, name: "Farm Artist", genre: "pop"),
                                title: "Loop me", genre: "pop", duration_ms: 31_000, released_on: (@now - 60.days).to_date).id
    @tracks[@farm_track] = 31_000
  end

  def listeners!
    created = @now - (@weeks + 4).weeks
    @listeners = Array.new(@size) do |index|
      scenes = @random.rand < 0.6 ? [ pick(@scenes) ] : [ pick(@scenes), pick(@scenes) ].uniq
      user, = User.create_with_token!(token: "listener-#{index + 1}", name: "Listener #{index + 1}",
                                      genres: scenes.map(&:genre).uniq.first(1), created_at: created, updated_at: created)
      rate = @random.rand < HEAVY ? @plays_per_week * 8 : @plays_per_week
      Listener.new(id: user.id, index: index + 1, scenes:, plays_per_week: rate)
    end
    @loop_listener = @listeners.first.id
    @farm_listeners = @listeners.last(@farms).map(&:id)
  end

  def play(listener, at)
    own = @random.rand >= EXPLORE
    scene = own ? listener.scenes[@random.rand(listener.scenes.size)] : @global
    track = weighted(scene)
    liked = listener.scenes.include?(@scene_by_track[track])
    duration = @tracks.fetch(track)
    if @random.rand < (liked ? 0.1 : 0.6)
      ms, reason = 1_000 + @random.rand(24_000), "skipped"
    elsif @random.rand < 0.7
      ms, reason = duration, "finished"
    else
      ms, reason = 30_000 + @random.rand(duration - 30_000), "stopped"
    end
    { user_id: listener.id, event_id: uuid, track_id: track, started_at: at, ms_played: ms, reason: }
  end

  # The fan: one song 25 times a day, on ten days. The farm: one 31-second
  # track every 32 seconds, 18 hours a day, on five days.
  def farm_and_loop(from, days, rows, flush)
    loved = @listeners.first.scenes.first.tracks.first
    [ days, 10 ].min.times do |day|
      25.times { |i| rows << loop_play(@loop_listener, loved, from + day.days + 8.hours + (i * 4).minutes) }
    end
    @farm_listeners.each do |user|
      [ days, 5 ].min.times do |day|
        (18 * 3600 / 32).times { |i| rows << loop_play(user, @farm_track, from + day.days + (i * 32).seconds) }
        flush.() if rows.size >= 10_000
      end
    end
  end

  def loop_play(user, track, at)
    { user_id: user, event_id: uuid, track_id: track, started_at: at, ms_played: @tracks.fetch(track), reason: "finished" }
  end

  # A version 4 UUID from the world's own random numbers, so a seed gives the same world.
  def uuid
    hex = @random.bytes(16).unpack1("H*")
    "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-#{(8 + hex[16].hex % 4).to_s(16)}#{hex[17, 3]}-#{hex[20, 12]}"
  end

  def pick(list) = list[@random.rand(list.size)]

  def cumulative(weights)
    sum = 0.0
    total = weights.sum
    weights.map { |w| sum += w / total }
  end

  def weighted(scene)
    x = @random.rand
    scene.tracks[scene.weights.bsearch_index { |c| c >= x } || scene.tracks.size - 1]
  end

  # Knuth: fine for the small means used here.
  def poisson(mean)
    return poisson(mean / 2) + poisson(mean / 2) if mean > 500

    limit = Math.exp(-mean)
    k = 0
    p = 1.0
    loop do
      p *= @random.rand
      break if p <= limit

      k += 1
    end
    k
  end
end
