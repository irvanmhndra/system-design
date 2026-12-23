# bin/worker: takes tasks from the queue with a few threads, and moves view
# counts to Postgres. Start as many as there are machines; they share the work.
class Worker
  def self.run(threads:) = new(threads).run

  def initialize(threads)
    @threads = threads
    @name = "#{Socket.gethostname}-#{Process.pid}"
    @stop = false
  end

  def run
    %w[INT TERM].each { |signal| trap(signal) { @stop = true } }
    log "started with #{@threads} threads"
    workers = Array.new(@threads) { |i| Thread.new { work("#{@name}-#{i}") } }
    workers << Thread.new { maintain }
    workers.each(&:join)
    log "stopped"
  end

  private

  def work(name)
    work_once(name) until @stop
  end

  def work_once(name)
    task = db { TaskQueue.claim(name) }
    return sleep(rand(0.2..0.4)) unless task

    log "#{task.kind} ##{task.id} of video #{task.video_id}#{" #{task.rendition}" if task.rendition}#{" ##{task.args['index']}" if task.args['index']} (attempt #{task.attempts})"
    outcome = db { TaskQueue.run(task) }
    log "lost task ##{task.id}: it was cancelled or taken over, its work is thrown away" if outcome == :lost
    log "task ##{task.id} failed, will retry" if outcome == :retry
    log "task ##{task.id} failed for good" if outcome == :failed
  rescue StandardError => e
    log "#{e.class}: #{e.message}"
    sleep 1
  end

  def maintain
    tick = 0
    until @stop
      maintain_once(tick)
      tick += 1
      sleep 2
    end
  end

  def maintain_once(tick)
    db do
      ViewCounter.flush
      if (tick % 30).zero?
        Upload.expire!
        ViewCounter.prune
        Media.sweep_scratch
      end
    end
  rescue StandardError => e
    log "maintenance: #{e.class}: #{e.message}"
  end

  def db(&) = ActiveRecord::Base.connection_pool.with_connection(&)

  def log(message)
    $stdout.puts "#{Time.now.utc.strftime('%H:%M:%S.%L')} worker #{Process.pid}: #{message}"
    $stdout.flush
  end
end
