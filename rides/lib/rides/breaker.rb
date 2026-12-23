module Rides
  # Leaves a side that failed alone for a while, so one frozen shard doesn't hold up
  # every phone for its whole timeout, again and again.
  class Breaker
    def initialize(rest: 1.0, clock: -> { Rides.now })
      @rest = rest
      @clock = clock
      @until = -Float::INFINITY
    end

    def call
      raise IOError, "resting after a failure" if @clock.() < @until

      begin
        yield
      rescue *Connection::FAILURES
        # Only a real failure starts a rest. The first version also caught its own
        # "resting" error here, so a side that failed once was left alone for good.
        @until = @clock.() + @rest
        raise
      end
    end
  end
end
