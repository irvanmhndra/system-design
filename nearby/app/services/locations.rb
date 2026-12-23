# Where the drivers are, in Redis: a hash for each cell with the free drivers in it,
# and one for each driver. Losing all of it costs four seconds, until every phone
# has sent its place again. So nothing here has to be kept, and nothing here
# decides: who really is free, Postgres knows.
module Locations
  MOVE = File.read(File.join(__dir__, "move.lua")).freeze
  # Removes drivers from a cell that haven't been heard of. Looks again at the time,
  # because one of them may have come back since we read it.
  SWEEP = <<~LUA.freeze
    for i = 2, #ARGV do
      local entry = redis.call('HGET', KEYS[1], ARGV[i])
      if entry and tonumber(entry:match('[^,]+$')) < tonumber(ARGV[1]) then redis.call('HDEL', KEYS[1], ARGV[i]) end
    end
  LUA
  HIDE = <<~LUA.freeze
    local old = redis.call('HMGET', KEYS[1], 'cell', 'free')
    if old[2] == '1' then
      redis.call('HDEL', ARGV[1] .. old[1], ARGV[2])
      redis.call('HSET', KEYS[1], 'free', '0')
    end
  LUA
  SHA = [ MOVE, SWEEP, HIDE ].to_h { |script| [ script, Digest::SHA1.hexdigest(script) ] }.freeze

  Found = Data.define(:id, :lat, :lng, :meters)
  Place = Data.define(:lat, :lng, :seconds_ago)

  class << self
    # number: rises with every message of this phone. Returns whether it was news.
    def move(id, lat, lng, number, free:) = run(MOVE, [ driver(id) ], move_arguments(id, lat, lng, number, free)) == 1

    # Many at once, for the simulator.
    def move_all(entries)
      load_scripts
      redis.pipelined { |pipe| entries.each { |id, lat, lng, number, free| pipe.call("EVALSHA", SHA[MOVE], 1, driver(id), *move_arguments(id, lat, lng, number, free)) } }
    end

    # Not to be found any more, as soon as they have something to do.
    def hide(id) = run(HIDE, [ driver(id) ], [ cells, id ])

    def find(ids)
      return {} if ids.empty?

      now, *places = redis.pipelined { |pipe| [ pipe.call("TIME"), *ids.map { |id| pipe.call("HMGET", driver(id), "lat", "lng", "at") } ] }
      ids.zip(places).filter_map { |id, (lat, lng, at)| [ id, Place.new(lat: lat.to_f, lng: lng.to_f, seconds_ago: [ now[0].to_i - at.to_i, 0 ].max) ] if lat }.to_h
    end

    # Free drivers, nearest first.
    def nearest(lat, lng, count, within:, except: [])
      except = except.to_set
      Cells.nearest(lat, lng, count, within:) { |cells| read(cells).reject { |id, *| except.include?(id) } }
           .map { |meters, id, a, b| Found.new(id:, lat: a, lng: b, meters:) }
    end

    # Only for the demo's map; reads every key.
    def everyone
      keys = redis.with { |connection| connection.scan(match: "#{Nearby.settings.prefix}driver:*", count: 1000).to_a }.uniq
      redis.pipelined { |pipe| keys.each { |key| pipe.call("HMGET", key, "lat", "lng", "free", "at") } }.zip(keys)
           .filter_map { |(lat, lng, free, _), key| { id: key[/\d+\z/].to_i, lat: lat.to_f, lng: lng.to_f, free: free == "1" } if lat }
    end

    def redis
      @redis = nil if @url != Nearby.settings.redis_url
      @url = Nearby.settings.redis_url
      # Everything here may run twice, so a connection that died in the pool is simply tried again.
      @redis ||= RedisClient.config(url: @url, timeout: 0.5, reconnect_attempts: 1).new_pool(size: Integer(ENV.fetch("REDIS_POOL", 20)), timeout: 0.5)
    end

    private

    def driver(id) = "#{Nearby.settings.prefix}driver:#{id}"
    def cells = "#{Nearby.settings.prefix}cell:"
    def keep = (Nearby.settings.fresh_seconds * 4).ceil
    def move_arguments(id, lat, lng, number, free) = [ cells, id, Cells.name(*Cells.at(lat, lng)), lat, lng, number, free ? 1 : 0, keep ]

    # One trip to Redis for all cells of a circle.
    def read(list)
      keys = list.map { |cell| "#{cells}#{Cells.name(*cell)}" }
      now, *contents = redis.pipelined { |pipe| [ pipe.call("TIME"), *keys.map { |key| pipe.call("HGETALL", key) } ] }
      oldest = now[0].to_i - Nearby.settings.fresh_seconds
      keys.zip(contents).flat_map do |key, entries|
        here, gone = entries.map { |id, text| [ id.to_i, *text.split(",").map(&:to_f) ] }.partition { |entry| entry[3] >= oldest }
        run(SWEEP, [ key ], [ oldest, *gone.map(&:first) ]) if gone.any?
        here.map { |id, lat, lng, _| [ id, lat, lng ] }
      end
    end

    def run(script, keys, arguments)
      redis.call("EVALSHA", SHA[script], keys.size, *keys, *arguments)
    rescue RedisClient::NoScriptError
      redis.call("EVAL", script, keys.size, *keys, *arguments)
    end

    # Inside a pipeline there is no second try.
    def load_scripts = redis.call("SCRIPT", "LOAD", MOVE)
  end
end
