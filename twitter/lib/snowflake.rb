# Twitter-style Snowflake IDs: 64-bit integers that sort by creation time,
# generated without asking the database.
#
#   | 41 bits: ms since EPOCH | 10 bits: worker id | 12 bits: sequence |
#
# Why not auto-increment? With many DB shards there is no single counter, and
# time-ordered ids let "newest first" be ORDER BY id DESC — which is also a
# perfect pagination cursor. Each app instance needs a unique WORKER_ID (0..1023).
class Snowflake
  EPOCH_MS = 1_767_225_600_000 # 2026-01-01T00:00:00Z
  WORKER_BITS = 10
  SEQUENCE_BITS = 12
  MAX_SEQUENCE = (1 << SEQUENCE_BITS) - 1

  def initialize(worker_id: Integer(ENV.fetch("WORKER_ID", 0)), clock: -> { Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond) })
    raise ArgumentError, "worker_id must be 0..1023" unless (0...(1 << WORKER_BITS)).cover?(worker_id)

    @worker_id = worker_id
    @clock = clock
    @last_ms = -1
    @sequence = 0
    @mutex = Mutex.new # Puma runs threads; two threads must never get the same id
  end

  def next_id
    @mutex.synchronize do
      now = @clock.call
      now = @last_ms if now < @last_ms # clock moved backwards (NTP): never go back in time

      if now == @last_ms
        @sequence = (@sequence + 1) & MAX_SEQUENCE
        now = wait_next_ms(@last_ms) if @sequence.zero? # 4096 ids this ms already
      else
        @sequence = 0
      end

      @last_ms = now
      ((now - EPOCH_MS) << (WORKER_BITS + SEQUENCE_BITS)) | (@worker_id << SEQUENCE_BITS) | @sequence
    end
  end

  def self.time_of(id) = Time.at((EPOCH_MS + (id >> (WORKER_BITS + SEQUENCE_BITS))) / 1000.0).utc

  # One generator per process, created at load time (a lazy `||=` could race
  # and build two generators with the same worker id -> duplicate ids).
  def self.default = DEFAULT

  private

  def wait_next_ms(last)
    now = @clock.call
    now = @clock.call while now <= last
    now
  end

  DEFAULT = new
end
