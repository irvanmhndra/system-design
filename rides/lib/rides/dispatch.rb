module Rides
  # One shard, with two jobs that are sharded differently:
  #
  # - Where drivers are, filed under small hexagons. Sharded by place: a search only
  #   asks the shards around the rider. A driver that moves into another shard's area
  #   is filed there from its next ping on.
  # - What each driver is doing: an offer it hasn't answered, the trip it got. Sharded
  #   by driver: every driver has one home shard that never changes. Kept with its
  #   location instead, an offer would stay behind in the old shard whenever a driver
  #   crossed a line, and the trip it had just said yes to would be lost.
  #
  # Locations are not written down: phones ping every half second, so a shard that
  # restarts knows where everybody is again within a second. Offers and trips are, in a
  # journal, before the answer goes out. The first version kept them in memory too, and
  # the simulation found the price: a shard assigned a trip, the answer got lost, the
  # shard restarted and forgot, and the retry heard "no". The workflow gave the trip to
  # a second driver while the first was already driving it.
  class Dispatch
    STALE = 3.0 # a driver not heard from for this long is not offered anything
    HOLD = 15.0 # an offer keeps a driver for at most this long
    STATES = %w[free busy].freeze

    attr_reader :name

    def initialize(name, journal:, clock: -> { Rides.clock })
      @name = name
      @journal = journal
      @clock = clock
      @located = {} # drivers in this shard's area
      @cells = {}
      @homes = {} # drivers whose home this shard is
      journal.records.each { |record| apply(record) }
    end

    def written = @journal.written

    # Where a phone is, and whether its driver is free, as the phone sees it.
    def ping(id, lat, lng, state)
      driver = (@located[id] ||= { "id" => id })
      cell = Hex.cell(lat, lng, 1)
      if driver["cell"] != cell
        @cells[driver["cell"]]&.delete(id)
        (@cells[cell] ||= Set.new) << id
      end
      driver.merge!("lat" => lat, "lng" => lng, "cell" => cell, "seen" => @clock.(), "state" => state)
      {}
    end

    # The driver drove into another shard's area.
    def leave(id)
      driver = @located.delete(id) or return
      @cells[driver["cell"]]&.delete(id)
    end

    # Free drivers within rings small hexagons, nearest first. A driver free here may
    # just have been offered a trip by its home shard: then the offer fails, and the
    # workflow tries the next one.
    def nearest(lat, lng, rings, exclude: [], limit: 3)
      now = @clock.()
      Hex.disk(Hex.cell(lat, lng, 1), rings)
        .flat_map { |cell| @cells.fetch(cell, []).to_a }
        .map { |id| @located[id] }
        .select { |driver| now - driver["seen"] <= STALE && driver["state"] == "free" && !exclude.include?(driver["id"]) }
        .map { |driver| { "driver" => driver["id"], "km" => Hex.km([ lat, lng ], driver.values_at("lat", "lng")).round(3) } }
        .min_by(limit) { |found| found["km"] }
    end

    # A phone asks its home shard what there is for it.
    def poll(id, state)
      home = (@homes[id] ||= {})
      home.merge!("seen" => @clock.(), "state" => state)
      { "offer" => live_offer(home), "assigned" => home["assigned"] }
    end

    # Keep a driver for a trip until it answers. Asking again for the same trip is fine.
    def offer(id, trip)
      home = @homes[id] or return false
      return true if live_offer(home) == trip
      return false unless @clock.() - home["seen"] <= STALE && home["state"] == "free" && home["assigned"].nil? && live_offer(home).nil?

      write("driver" => id, "offer" => { "trip" => trip, "until" => @clock.() + HOLD })
      true
    end

    # The driver said yes. Only works while the offer still stands: if this shard
    # restarted and forgot it, the driver may already have taken another trip.
    def assign(id, trip)
      home = @homes[id] or return false
      return true if home["assigned"] == trip
      return false unless live_offer(home) == trip

      write("driver" => id, "offer" => nil, "assigned" => trip)
      true
    end

    def release(id, trip)
      home = @homes[id] or return true
      change = {}
      change["offer"] = nil if home.dig("offer", "trip") == trip
      change["assigned"] = nil if home["assigned"] == trip
      write(change.merge("driver" => id)) if change.any?
      true
    end

    # A question from the network.
    def handle(request)
      api, id = request.values_at("api", "driver")
      unless %w[nearest status].include?(api) || id.is_a?(String) && id.match?(/\A[\w-]{1,40}\z/)
        raise Refused.new("bad_request", "which driver?")
      end

      case api
      when "ping"
        lat, lng, state = request.values_at("lat", "lng", "state")
        raise Refused.new("bad_request", "a ping is lat, lng and a state, free or busy") unless lat.is_a?(Numeric) && lng.is_a?(Numeric) && STATES.include?(state)

        ping(id, lat, lng, state)
      when "leave"
        leave(id)
        {}
      when "nearest"
        lat, lng, rings, exclude = request.values_at("lat", "lng", "rings", "exclude")
        unless lat.is_a?(Numeric) && lng.is_a?(Numeric) && rings.is_a?(Integer) && rings.between?(0, 12) && exclude.is_a?(Array)
          raise Refused.new("bad_request", "nearest is lat, lng, rings (0 to 12) and exclude")
        end

        { "found" => nearest(lat, lng, rings, exclude:) }
      when "poll"
        raise Refused.new("bad_request", "a poll has a state, free or busy") unless STATES.include?(request["state"])

        poll(id, request["state"])
      when "offer", "assign", "release"
        raise Refused.new("bad_request", "which trip?") unless request["trip"].is_a?(String)

        { "ok" => public_send(api, id, request["trip"]) }
      when "status" then status
      else raise Refused, "unknown_api"
      end
    end

    # The drivers in this shard's area, for the page.
    def status
      now = @clock.()
      drivers = @located.values.map do |driver|
        state = now - driver["seen"] > STALE ? "silent" : driver["state"]
        { "id" => driver["id"], "lat" => driver["lat"], "lng" => driver["lng"], "state" => state }
      end
      { "name" => @name, "drivers" => drivers.sort_by { |driver| driver["id"] }, "homes" => @homes.size, "offers" => @homes.count { |_, home| live_offer(home) } }
    end

    private

    def live_offer(home)
      offer = home["offer"] or return
      offer["trip"] if offer["until"] >= @clock.()
    end

    def write(record)
      @journal.append(record)
      apply(record)
    end

    def apply(record)
      home = (@homes[record["driver"]] ||= { "seen" => -Float::INFINITY })
      %w[offer assigned].each { |key| home[key] = record[key] if record.key?(key) }
    end
  end
end
