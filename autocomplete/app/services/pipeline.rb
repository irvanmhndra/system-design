# bin/pipeline: moves counts to Postgres, builds new versions and brings them into
# service. Two may run at once (one to take over from the other): flushing is
# safe to do twice, building has a lock, and the serving row is locked.
class Pipeline
  def run
    stop = false
    %w[INT TERM].each { |signal| trap(signal) { stop = true } }
    log "started"
    loops = { flush: 1, advance: 0.3, build: 0.5, prune: 600 }.map do |name, seconds|
      Thread.new do
        due = 0
        until stop
          if Typeahead.now >= due
            step(name)
            due = Typeahead.now + seconds
          end
          sleep 0.1
        end
      end
    end
    loops.each(&:join)
    log "stopped"
  end

  # A failure (Postgres or Redis is away) is tried again on the next round.
  def step(name)
    Rails.application.executor.wrap { send(name) }
  rescue StandardError => e
    log "#{name}: #{e.class}: #{e.message}"
  end

  private

  def flush = SearchLog.flush
  def prune = SearchLog.prune

  def advance
    version = Serving.advance
    log "version #{version} is active" if version
  end

  def build
    return unless @last_build.nil? || Typeahead.now - @last_build >= Typeahead.settings.build_seconds || Serving.row.build_requested

    @last_build = Typeahead.now
    snapshot = SnapshotBuilder.run or return
    log "built version #{snapshot.id}: #{snapshot.phrases} phrases in #{(Typeahead.now - @last_build).round(1)} s, #{snapshot.state} #{snapshot.error}"
  end

  def log(message)
    $stdout.puts("#{Time.now.strftime('%H:%M:%S.%L')} pipeline #{Process.pid}: #{message}")
    $stdout.flush
  end
end
