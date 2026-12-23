# bin/worker: finishes what the API couldn't, sends webhooks, releases balances,
# reads settlement reports. As many as you like may run.
class Worker
  def initialize(threads: 4)
    @threads = threads
  end

  def run
    @stop = false
    %w[INT TERM].each { |signal| trap(signal) { @stop = true } }
    log "started"
    loops = Array.new(@threads) { repeat("operations", 0.2) { drain(Operations) } }
    loops += Array.new(@threads) { repeat("webhooks", 0.2) { drain(Deliver) } }
    loops << repeat("release", 1) { drain(Release) }
    loops << repeat("settlements", Pay.settings.settlement_seconds) { Reconcile.run }
    loops << repeat("audit", 60) { Audit.run[:problems].each { |problem| log "AUDIT: #{problem}" } }
    loops.each(&:join)
    log "stopped"
  end

  private

  def drain(queue)
    nil while !@stop && queue.work_one
  end

  def repeat(name, seconds)
    Thread.new do
      until @stop
        begin
          Rails.application.executor.wrap { yield }
        rescue StandardError => e # Postgres or the provider is away: next round
          log "#{name}: #{e.class}: #{e.message.lines.first&.strip}"
        end
        due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        sleep 0.1 until @stop || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= due
      end
    end
  end

  def log(message)
    $stdout.puts("#{Time.now.strftime('%H:%M:%S.%L')} worker #{Process.pid}: #{message}")
    $stdout.flush
  end
end
