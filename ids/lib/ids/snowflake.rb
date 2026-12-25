module Ids
  # Gives out ids of one worker. No network, no disk: a clock and a counter.
  #
  # `window` is [after, till] in milliseconds: the only times this worker may write
  # into its ids. See Registry for why that is enough.
  class Snowflake
    TOLERANCE = 10 # milliseconds that the clock may go back without anybody noticing

    attr_reader :worker, :last
    attr_writer :window

    def initialize(worker, window:, clock: -> { Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) }, pause: ->(ms) { sleep(ms / 1000.0) })
      @worker, @window, @clock, @pause = worker, window, clock, pause
      @last, @sequence = 0, 0
      @lock = Mutex.new
    end

    def next_id = @lock.synchronize { take }
    def next_ids(count) = @lock.synchronize { Array.new(count) { take } }

    private

    def take
      time = now
      if time == @last
        @sequence += 1
        time = following if @sequence == Layout::SEQUENCES
      end
      @sequence = 0 if time > @last
      check(time)
      @last = time
      Layout.pack(time, @worker, @sequence)
    end

    # Clocks go back: NTP corrects them, machines get moved. A bit is ridden out by
    # staying in the last millisecond. More is a broken clock, and guessing how
    # broken is how duplicates are made.
    def now
      time = @clock.call
      return time if time >= @last
      raise ClockBehind, "the clock went back by #{@last - time} ms" if @last - time > TOLERANCE

      @last
    end

    # All 4096 of this millisecond are gone.
    def following
      loop do
        time = now
        return time if time > @last

        @pause.call(@last - @clock.call + 1)
      end
    end

    def check(time)
      after, till = @window
      raise OutsideLease, "#{time} is not in #{after}..#{till}" unless time > after && time <= till
    end
  end
end
