# Measures Discover Weekly the way it is judged: did it name tracks the
# listener went on to discover by themselves?
#
# Build the lists from the plays before a week, then let the world play that
# week. A listener's discoveries are the tracks they streamed that week and
# had never played before. A list hits if it names at least one of them.
# Compared with the simplest thing that could work: the 30 most streamed
# tracks of the week before that the listener hasn't heard (two per artist).
class Evaluation
  Score = Data.define(:listeners, :hit_rate, :recall, :own_scene)

  def initialize(world, week)
    @world = world
    @week = week.to_date
    @start = @week.to_time(:utc)
    @skip = [ world.loop_listener, *world.farm_listeners ]
  end

  def call
    discoveries = discovered
    {
      discover_weekly: score(discoveries, ->(user) { DiscoverWeeklyEntry.where(week: @week, user_id: user).pluck(:track_id) }),
      most_popular: score(discoveries, ->(user) { popular_for(user) })
    }
  end

  private

  def discovered
    before = Play.where(started_at: ...@start).distinct.pluck(:user_id, :track_id).to_set
    found = Hash.new { |hash, key| hash[key] = Set.new }
    Play.where(started_at: @start...(@start + 7.days), ms_played: Play::STREAM_MS..)
        .where.not(user_id: @skip).distinct.pluck(:user_id, :track_id)
        .each { |user, track| found[user] << track unless before.include?([ user, track ]) }
    found
  end

  def score(discoveries, list_for)
    hits = 0
    found = 0
    own = 0
    picked = 0
    discoveries.each do |user, tracks|
      list = list_for.(user)
      common = (list & tracks.to_a).size
      hits += 1 if common.positive?
      found += common
      scenes = @world.scenes_of(user)
      own += list.count { |track| scenes.include?(@world.scene_of(track)) }
      picked += list.size
    end
    Score.new(listeners: discoveries.size, hit_rate: ratio(hits, discoveries.size),
              recall: ratio(found, discoveries.values.sum(&:size)), own_scene: ratio(own, picked))
  end

  def popular_for(user)
    @popular ||= Play.joins(:track).where(started_at: (@start - 7.days)...@start, ms_played: Play::STREAM_MS..)
                     .where.not(user_id: @skip)
                     .group("tracks.id", "tracks.artist_id").order(Arel.sql("count(*) DESC, tracks.id"))
                     .limit(500).pluck("tracks.id", "tracks.artist_id")
    heard = Play.where(user_id: user, started_at: ...@start).distinct.pluck(:track_id).to_set
    per_artist = Hash.new(0)
    @popular.each_with_object([]) do |(track, artist), list|
      break list if list.size == Recommender::SIZE
      next if heard.include?(track) || per_artist[artist] >= Recommender::PER_ARTIST

      per_artist[artist] += 1
      list << track
    end
  end

  def ratio(a, b) = b.zero? ? 0.0 : (a.to_f / b).round(3)
end
