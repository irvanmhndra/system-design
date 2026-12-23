module Rides
  # Pretend drivers and riders. Each driver's phone moves around its city, tells the
  # shard that owns where it is, asks its home shard for offers, answers them, drives,
  # and says when the ride is over. It keeps one trip at a time on its own, as a real driver would; and it remembers
  # every ride it did, to check afterwards against what the workflows say.
  #
  # Time is given from outside, so the specs can run hours in a second.
  class City
    PING_EVERY = 0.5
    SPEED = 0.5 # km a second: fast, to cross the Jakarta line now and then
    WAIT_FOR_TRIP = 15.0 # after saying yes, how long a phone waits to hear it got the trip

    attr_reader :rides, :started, :drivers, :crossings

    # answer_yes, answer_never: chances that a driver takes an offer, or never answers.
    def initialize(random:, ping:, leave:, signal:, start:, drivers: 15, riders: 1.0, answer_yes: 0.8, answer_never: 0.05, ride: 2.0..5.0, cities: CITIES.keys)
      @random = random
      @ping, @leave, @signal, @start = ping, leave, signal, start
      @riders = riders
      @answer_yes = answer_yes
      @answer_never = answer_never
      @ride = ride
      @cities = cities
      @drivers = cities.flat_map do |city|
        Array.new(drivers) do |i|
          point = Map.place(city, random)
          { "id" => "#{city}-#{i}", "city" => city, "at" => point, "heading" => random.rand * 2 * Math::PI, "state" => "free", "next_ping" => random.rand * PING_EVERY }
        end
      end
      @rides = [] # [driver, trip, started, ended]
      @started = []
      @riding = true
      @owed = 0.0
      @trips = 0
      @crossings = 0
      @asking = [] # requests the engine didn't take yet: asked again, with the same id
    end

    def stop_riders = @riding = false

    def step(now, dt)
      @drivers.each do |driver|
        move(driver, dt)
        next if now < driver["next_ping"]

        driver["next_ping"] = now + PING_EVERY
        act(driver, now)
      end
      ask_for_rides(@riding ? dt : 0)
    end

    def busy = @drivers.count { |driver| driver["state"] != "free" } + @asking.size

    private

    def move(driver, dt)
      x, y = Hex.xy(*driver["at"])
      point = Hex.latlng(x + SPEED * dt * Math.cos(driver["heading"]), y + SPEED * dt * Math.sin(driver["heading"])).map { |v| v.round(5) }
      if Map.city(*point) == driver["city"]
        driver["at"] = point
      else
        driver["heading"] = @random.rand * 2 * Math::PI
      end
    end

    def act(driver, now)
      shard = Map.shard(*driver["at"])
      if driver["shard"] && driver["shard"] != shard
        @crossings += 1
        quietly { @leave.(driver["shard"], driver["id"]) } # the old shard forgets it at once
      end
      driver["shard"] = shard
      state = driver["state"] == "free" ? "free" : "busy"
      quietly { @ping.(shard, { "api" => "ping", "driver" => driver["id"], "lat" => driver["at"][0], "lng" => driver["at"][1], "state" => state }) }
      answer = quietly { @ping.(Map.home(driver["id"]), { "api" => "poll", "driver" => driver["id"], "state" => state }) }
      decide(driver, answer, now) if answer
      finish(driver, now) if driver["state"] == "busy" && now >= driver["done_at"]
      say(driver, now) if driver["state"] == "deciding" && now >= driver["answer_at"]
    end

    def decide(driver, answer, now)
      case driver["state"]
      when "free"
        return unless (trip = answer["offer"])
        return driver["state"] = "ignoring" if @random.rand < @answer_never

        driver.merge!("state" => "deciding", "trip" => trip, "yes" => @random.rand < @answer_yes, "answer_at" => now + 0.2 + @random.rand * 1.3)
      when "ignoring"
        driver["state"] = "free" unless answer["offer"]
      when "pending"
        if answer["assigned"] == driver["trip"]
          driver.merge!("state" => "busy", "since" => now, "done_at" => now + @random.rand(@ride))
        elsif answer["offer"] != driver["trip"] || now - driver["since"] > WAIT_FOR_TRIP
          driver["state"] = "free" # too late, or the shard forgot: the trip went to somebody else
        end
      end
    end

    def say(driver, now)
      sent = quietly { @signal.(driver["trip"], "answer:#{driver['id']}", { "accept" => driver["yes"] }) || true }
      return unless sent

      driver["state"] = driver["yes"] && sent != :closed ? "pending" : "free"
      driver["since"] = now
    end

    def finish(driver, now)
      sent = quietly { @signal.(driver["trip"], "dropped:#{driver['id']}", {}) || true }
      return unless sent

      @rides << [ driver["id"], driver["trip"], driver["since"], now ]
      driver["state"] = "free"
    end

    # A rider's phone asks again with the same id until the engine says it has the
    # trip; starting is idempotent, so a lost answer can't make two trips.
    def ask_for_rides(dt)
      @owed += @riders * dt
      while @owed >= 1
        @owed -= 1
        city = @cities[@random.rand(@cities.size)]
        id = "trip-#{(@trips += 1).to_s.rjust(5, '0')}-#{@random.rand(36**4).to_s(36)}"
        @asking << [ id, { "from" => Map.place(city, @random), "to" => Map.place(city, @random), "rider" => "rider-#{@random.rand(1000)}", "city" => city } ]
      end
      @asking.reject! { |id, input| quietly { @start.(id, input) } && @started << id }
    end

    # The network may fail; a phone just tries again at the next ping. A workflow that
    # has ended answers :closed.
    def quietly
      yield
    rescue Refused => e
      e.code == "closed" ? :closed : nil
    rescue StandardError
      nil
    end
  end
end
