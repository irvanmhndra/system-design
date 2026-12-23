# Runs ffmpeg or ffprobe as a child process, and stops it when asked to.
module Ffmpeg
  class Failed < StandardError; end
  # The task isn't ours any more (cancelled, or taken over): stop working on it.
  class Interrupted < StandardError; end

  TIMEOUT = 3600

  module_function

  # Returns what the command printed. Calls keep_going about once a second; when
  # it says false, the process is killed.
  def run(*command, keep_going: -> { true }, timeout: TIMEOUT)
    out = Tempfile.new("out")
    err = Tempfile.new("err")
    pid = Process.spawn(*command, in: File::NULL, out: out.path, err: err.path, pgroup: true)
    started = checked = now
    loop do
      _, status = Process.wait2(pid, Process::WNOHANG)
      if status
        pid = nil
        raise Failed, "#{File.basename(command.first)}: #{err.read.lines.last(3).join.strip.presence || status}"[0, 800] unless status.success?

        return out.read
      end
      raise Failed, "#{File.basename(command.first)} took longer than #{timeout} s" if now - started > timeout
      if now - checked >= 1
        checked = now
        raise Interrupted unless keep_going.call
      end
      sleep 0.02
    end
  ensure
    if pid
      Process.kill("KILL", -pid) rescue nil # rubocop:disable Style/RescueModifier
      Process.wait(pid) rescue nil # rubocop:disable Style/RescueModifier
    end
    out&.close!
    err&.close!
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
