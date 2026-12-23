module Exchange
  # The one thread that changes anything. Requests put their command into a queue and
  # wait. So there are no locks, no deadlocks and no question who was first.
  #
  # It takes all that is waiting, writes it to the journal, and only then carries it
  # out and answers. Whoever got an answer can rely on it, even if the power fails
  # in the next moment. And the more are waiting, the more share one fsync.
  class Sequencer
    BATCH = 1_000
    WAITING = 5_000

    class Busy < StandardError; end
    class Full < StandardError; end
    class Unknown < StandardError; end

    attr_reader :engine, :replayed

    def initialize(dir, sync: true, clock: -> { (Time.now.to_f * 1000).to_i }, on_failure: ->(error) { die(error) })
      FileUtils.mkdir_p(dir)
      # Two exchanges on one journal would both be right, and together wrong. Before
      # reading, because the other one could just be writing.
      @lock = File.open(File.join(dir, "lock"), "w")
      raise Busy, "another process uses #{dir}" unless @lock.flock(File::LOCK_EX | File::LOCK_NB)

      @engine, good, @replayed = Snapshot.recover(dir)
      @journal = Journal.new(Snapshot.journal(dir), good, sync:)
      @clock = clock
      @on_failure = on_failure
      @last_time = 0
      @queue = SizedQueue.new(WAITING)
      @markets = SYMBOLS.to_h { |symbol| [ symbol, @engine.market(symbol) ] }
      @thread = Thread.new { run }
    end

    # Waits until it is written and done.
    def submit(command, seconds: 5) = wait([ :write, command ], seconds)
    # Runs between two commands, so it never sees half a trade.
    def read(seconds: 5, &block) = wait([ :read, block ], seconds)
    # As of the last batch, without waiting. Never changed, only replaced.
    def market(symbol) = @markets[symbol]

    def close
      @queue.close
      @thread.join
      @journal.close
      @lock.close
    end

    private

    def wait(item, seconds)
      answer = Queue.new
      begin
        @queue.push([ *item, answer ], true)
      rescue ThreadError, ClosedQueueError
        raise Full # better to say so at once than to let everybody wait longer and longer
      end
      # It may still happen, or may have happened. The client_id finds out.
      answer.pop(timeout: seconds) or raise Unknown
    end

    def run
      while (first = @queue.pop)
        batch = [ first ]
        batch << @queue.pop(true) while batch.size < BATCH && !@queue.empty?
        work(batch)
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- see below
      # The disk is full, fsync failed, or there is a bug in the engine. Nobody
      # knows any more whether memory and journal say the same, so nothing may
      # go on from here. The next start begins with what is on the disk.
      @on_failure.call(e)
    end

    def work(batch)
      sequence = @engine.sequence
      @last_time = time = [ @clock.call, @last_time ].max # clocks go back sometimes; ours doesn't
      writes = batch.filter_map { |kind, command, _| command.merge("sequence" => sequence += 1, "at" => time) if kind == :write }
      @journal.append(writes) if writes.any?
      results = batch.map { |kind, what, answer| [ answer, kind == :write ? @engine.apply(writes.shift) : what.call(@engine) ] }
      @markets = SYMBOLS.to_h { |symbol| [ symbol, @engine.market(symbol) ] } if @engine.sequence != @markets.each_value.first["sequence"]
      results.each { |answer, result| answer << result }
    end

    def self.die(error)
      warn "stopped: #{error.class}: #{error.message}", error.backtrace.first(5)
      exit!(1)
    end
    private_class_method :die
  end
end
