module Leaderboard
  # Postgres first, then Redis. If we die in between, or Redis is away, nobody loses
  # points: `tick` brings Redis up to date again.
  class Service
    attr_reader :ranks, :store

    def initialize(store, ranks, clock: -> { Time.now })
      @store, @ranks, @clock = store, ranks, clock
      @swept = clock.call - 3600
    end

    def record(match, player, points)
      raise Invalid, "points must be 1 to 10000" unless points.is_a?(Integer) && points.between?(1, 10_000)
      [ match, player ].each { |id| raise Invalid, "ids are 1 to 64 letters, digits, - or _" unless id.is_a?(String) && id.match?(/\A[\w-]{1,64}\z/) }

      sums, added = @store.record(match, player, points, @clock.call)
      begin
        @ranks.put(sums.map { |board, (total, at)| [ board, player, Value.pack(total, at) ] })
      rescue Unavailable => error
        warn "saved, but not ranked yet: #{error.message}"
      end
      { added:, points: sums.transform_values(&:first) }
    end

    # Every few seconds, in every process.
    def tick
      now = @clock.call
      if @ranks.ready?
        # What changed lately, once more. It costs little, and GT ignores what is there.
        @store.each_total(boards(now), since: @swept - 60) { |rows| @ranks.put(rows) }
      else
        rebuild(now)
      end
      @swept = now
    rescue Unavailable, PG::Error => error
      warn "tick: #{error.message.lines.first&.strip}"
    end

    def rebuild(now = @clock.call)
      @store.alone do
        next if @ranks.ready? # somebody was faster

        @ranks.rebuild { |put| @store.each_total(boards(now)) { |rows| put.(rows) } }
      end
    end

    def board(name) = Periods.find(name, @clock.call)

    private

    def boards(now) = Periods.boards(now).values
  end
end
