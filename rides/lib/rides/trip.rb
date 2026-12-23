module Rides
  ANSWER_WITHIN = 8 # seconds a driver has to say yes
  RIDE_WITHIN = 40 # seconds a ride may take before we stop waiting for it
  SEARCH_RINGS = [ 4, 7, 10 ].freeze # small hexagons around the rider: 3.5, 6, 9 km
  ATTEMPTS = 8

  # One ride, from looking for a driver to taking the fare, as plain code. The engine
  # makes it survive crashes by running it again from its history, so everything that
  # talks to the world is an activity, and the rest does the same every time.
  def self.trip(w, input)
    from, to, rider = input.values_at("from", "to", "rider")
    tried = []
    driver = nil
    empty = 0
    ATTEMPTS.times do
      # Nobody near: look further, which means asking more shards.
      found = w.activity("find_driver", from, tried, SEARCH_RINGS[[ empty, SEARCH_RINGS.size - 1 ].min])
      unless found
        empty += 1
        next w.sleep(1.5)
      end

      tried << found["driver"]
      next unless w.activity("offer", found, w.id)

      answer = w.wait_signal("answer:#{found['driver']}", timeout: ANSWER_WITHIN)
      # A yes is not enough: if the shard restarted and forgot the offer, the driver
      # may have taken another trip since. And if it doesn't answer, only it knows
      # whether the driver is ours, so nobody else is asked meanwhile.
      if answer&.fetch("accept", false) && w.activity("assign", found, w.id, forever: true)
        driver = found
        break
      end
      release(w, found)
    end
    return { "status" => "no_driver", "tried" => tried.size } unless driver

    dropped = w.wait_signal("dropped:#{driver['driver']}", timeout: RIDE_WITHIN)
    # Until the shard has heard it: a driver whose trip never ends gets no other.
    w.activity("release", driver, w.id, forever: true)
    return { "status" => "driver_lost", "driver" => driver["driver"] } unless dropped

    fare = Rides.fare(from, to) # no activity needed: the same answer every time
    w.activity("charge", w.id, rider, fare, forever: true) # the wallet may be away for hours
    { "status" => "completed", "driver" => driver["driver"], "fare" => fare, "tried" => tried.size }
  end

  # A shard that stays away only means the driver is held until the offer runs out, so
  # that is no reason for the ride to fail. The failure is in the history, so every run
  # of the code goes on the same way.
  def self.release(w, found)
    w.activity("release", found, w.id)
  rescue ActivityFailed
    nil
  end

  WORKFLOWS = { "trip" => method(:trip) }.freeze

  # What activities do, given how to reach a shard (by name) and the wallet. A shard
  # that doesn't answer makes the activity fail, and the engine tries it again later;
  # except while searching, where the shards that do answer are enough.
  class Activities
    def initialize(shard:, wallet:)
      @shard = shard
      @wallet = wallet
    end

    def run(name, args)
      case name
      when "find_driver" then find_driver(*args)
      when "offer", "assign", "release"
        driver = args[0]["driver"]
        @shard.(Map.home(driver), { "api" => name, "driver" => driver, "trip" => args[1] })["ok"]
      when "charge" then @wallet.({ "api" => "charge", "key" => args[0], "rider" => args[1], "amount" => args[2] })
      else raise ArgumentError, "no activity #{name}"
      end
    end

    # Ask every shard that owns some of the cells around the rider, at the same time,
    # and take the nearest driver any of them has.
    def find_driver(from, exclude, rings)
      shards = Map.shards_near(*from, rings)
      answers = shards.map do |name|
        Thread.new do
          @shard.(name, { "api" => "nearest", "lat" => from[0], "lng" => from[1], "rings" => rings, "exclude" => exclude })["found"]
        rescue StandardError
          nil
        end
      end.map(&:value)
      raise IOError, "no shard near #{from.inspect} answers" if answers.all?(&:nil?)

      answers.compact.flatten.min_by { |found| found["km"] }&.merge("asked" => shards.size)
    end
  end
end
