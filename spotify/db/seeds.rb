# A simulated service: 1,000 listeners with eight weeks of plays, last month
# settled and this week's Discover Weekly built. Tokens are listener-1 to
# listener-1000; listener-1 is the fan who loops one song, the last three are
# a stream farm. The admin token is whatever ADMIN_TOKEN is set to.
#
#   bin/rails db:seed    (about half a minute, ~120 MB of audio)
now = Time.current.utc.beginning_of_week
world = World.create!(listeners: 1_000, weeks: 8, now:, seed: 7)
statement = Royalties.settle(now.to_date.prev_month.beginning_of_month)
run = Recommender.build(now.to_date)

# Audio only for what the page shows first, to keep the disk free.
demo = User.find_by!(name: "Listener 2")
wanted = DiscoverWeeklyEntry.where(week: run.week, user_id: demo.id).pluck(:track_id) +
         Track.order(popularity: :desc, id: :asc).limit(20).pluck(:id)
Track.where(id: wanted.uniq).find_each { |track| Audio.encode_tone!(track, seconds: 35) }

puts "#{User.count} listeners, #{Track.count} tracks, #{Play.count} plays"
puts "#{statement.month.strftime('%Y-%m')}: #{statement.streams} streams paid, #{statement.not_counted}"
puts "Discover Weekly #{run.week}: #{run.playlists} playlists, audio for #{AudioFile.distinct.count(:track_id)} tracks"
puts "Try it: http://localhost:8160 with token listener-2 (scenes #{world.scenes_of(demo.id).map(&:genre).join(', ')})"
