module Ids
  # One server: a borrowed number that is kept alive in the background. Giving out
  # an id never waits for the database. When the database is gone, ids are still
  # given out until the lease ends.
  class Worker
    def initialize(registry, holder: "#{Process.pid}-#{SecureRandom.hex(4)}", every: Registry::TTL / 3000.0, **options)
      @registry, @holder, @every, @options = registry, holder, every, options
      @lock = Mutex.new # a database connection is for one thread
      borrow
    end

    def number = @lease&.worker
    def next_ids(count) = (@snowflake or raise Unavailable, "no worker number is free").next_ids(count)

    def keep_alive
      @thread ||= Thread.new do
        loop do
          sleep @every
          tick
        end
      end
    end

    # A lost number isn't fought for: take another.
    def tick
      @lock.synchronize do
        renewed = @lease && @registry.renew(@lease)
        next borrow unless renewed

        @lease = renewed
        @snowflake.window = [ renewed.after, renewed.till ]
      end
    rescue PG::Error => error
      warn "the registry doesn't answer: #{error.message.lines.first&.strip}"
    end

    def stop
      @thread&.kill
      @lock.synchronize { @registry.release(@lease, @snowflake.last) if @lease }
      @snowflake = @lease = nil
    end

    private

    # A new number gets a new generator, and the old one keeps its own window. A
    # request that is still busy with the old number can't use the new one's times.
    def borrow
      @lease = @registry.acquire(@holder)
      @snowflake = @lease && Snowflake.new(@lease.worker, window: [ @lease.after, @lease.till ], **@options)
    end
  end
end
