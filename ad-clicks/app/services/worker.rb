# A worker process: bin/aggregator or bin/archiver. One thread per partition; the
# process owns at most `max` of them. Start several: when one dies, the others take
# over its partitions once their leases have run out.
class Worker
  def self.run(consumer_class, max:)
    new(consumer_class, max).run
  end

  def initialize(consumer_class, max)
    @consumer_class = consumer_class
    @max = max
    @owner = "#{Socket.gethostname}-#{Process.pid}-#{SecureRandom.hex(2)}"
    @owned = 0
    @lock = Mutex.new
    @stop = false
  end

  def run
    Checkpoint.ensure_all!
    %w[INT TERM].each { |signal| trap(signal) { @stop = true } }
    log "started, owns up to #{@max} partitions"
    threads = Array.new(Pipeline.settings.partitions) { |partition| Thread.new { work(@consumer_class.new(partition, owner: @owner)) } }
    threads.each(&:join)
    log "stopped"
  end

  private

  def work(consumer)
    until @stop
      begin
        ActiveRecord::Base.connection_pool.with_connection do
          if consumer.owned?
            consumer.step
            lost(consumer) unless consumer.owned?
          elsif !claim(consumer)
            sleep rand(0.4..0.6)
          end
        end
      rescue StandardError => e
        log "partition #{consumer.partition}: #{e.class}: #{e.message}"
        sleep 1
      end
    end
    ActiveRecord::Base.connection_pool.with_connection { consumer.release } if consumer.owned?
  end

  def claim(consumer)
    @lock.synchronize do
      return false if @owned >= @max || !consumer.claim

      @owned += 1
    end
    log "claimed partition #{consumer.partition} at #{consumer.position}"
    true
  end

  def lost(consumer)
    @lock.synchronize { @owned -= 1 }
    log "fenced: partition #{consumer.partition} was taken over, its last batch is thrown away"
  end

  def log(message)
    $stdout.puts "#{Time.now.utc.strftime('%H:%M:%S.%L')} #{@consumer_class::KIND} #{Process.pid}: #{message}"
    $stdout.flush
  end
end
