module Flix
  # A player's decisions, without the network: which quality to fetch next, when to
  # start, when it stalls. Whoever runs it does the fetching and tells it the time.
  #
  # The quality follows the buffer (like BBA): with less than RESERVOIR seconds, the
  # lowest; with more than CUSHION, the highest the link has shown it can carry; in
  # between, in proportion. The buffer says more than a bandwidth guess, and is calm.
  class Player
    START = 4 # seconds buffered before the picture starts
    AGAIN = 4 # after a stall
    FULL = 30 # don't fetch further ahead than this
    RESERVOIR = 6
    CUSHION = 20

    attr_reader :title, :buffer, :position, :stalls, :stalled_for, :startup, :bitrates, :switches, :next_segment, :failovers

    def initialize(title, from: 0, until_segment: Catalog::SEGMENTS)
      @title = title
      @next_segment = from
      @until = until_segment
      @position = from * SEGMENT.to_f
      @buffer = 0.0
      @waited = 0.0
      @playing = false
      @startup = nil
      @stalls = 0
      @stalled_for = 0.0
      @bitrates = []
      @switches = 0
      @failovers = 0
      @kbps = nil # what the link has shown
    end

    def started? = !@startup.nil?
    def playing? = @playing
    def done? = @position >= @until * SEGMENT - 1e-6
    def wants? = @next_segment < @until && @buffer < FULL

    def bitrate
      return LADDER.first if @buffer < RESERVOIR

      reachable = LADDER.select { |rate| @kbps.nil? || rate <= @kbps * 0.9 }
      reachable = [ LADDER.first ] if reachable.empty?
      step = ((@buffer - RESERVOIR) / (CUSHION - RESERVOIR) * (LADDER.size - 1)).floor.clamp(0, LADDER.size - 1)
      [ LADDER[step], reachable.last ].min
    end

    def fetched(bitrate, seconds)
      kbps = bitrate * SEGMENT / [ seconds, 1e-3 ].max
      @kbps = @kbps ? (0.7 * @kbps) + (0.3 * kbps) : kbps
      @switches += 1 if @bitrates.any? && @bitrates.last != bitrate
      @bitrates << bitrate
      @buffer += SEGMENT
      @next_segment += 1
    end

    def failed_over = @failovers += 1

    def tick(dt)
      if @playing
        played = [ dt, @buffer, @until * SEGMENT - @position ].min
        @position += played
        @buffer -= played
        return if done?
        return unless @buffer <= 1e-9

        @playing = false
        @stalls += 1
      elsif !done?
        @waited += dt
        @stalled_for += dt if started?
        enough = started? ? AGAIN : START
        return unless @buffer >= enough || (@next_segment >= @until && @buffer.positive?)

        @startup ||= @waited
        @playing = true
      end
    end

    def watched = @position
    def mean_bitrate = @bitrates.empty? ? 0 : @bitrates.sum / @bitrates.size
  end
end
