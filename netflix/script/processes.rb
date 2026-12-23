require "bundler/setup"
require "tmpdir"
require_relative "../lib/flix"

# The origin, six edges and the control plane as processes, to kill and freeze. Like
# bin/cluster, it starts what died again after restart_after seconds. Without video
# files: the edges send zeros of the right size.
class Processes
  ROOT = File.expand_path("..", __dir__)
  EDGES = Flix::REGIONS.flat_map { |region| [ "#{region}-1", "#{region}-2" ] }.freeze
  attr_reader :dir

  def initialize(first_port, env: {}, restart_after: 1.5)
    @ports = ([ "control", "origin" ] + EDGES).each_with_index.to_h { |name, i| [ name, first_port + i ] }
    @env = env
    @restart_after = restart_after
    @dir = Dir.mktmpdir("flix")
    @pids = {}
    @watchers = {}
    @lock = Mutex.new
  end

  def url(name) = "http://127.0.0.1:#{@ports.fetch(name)}"

  def command(name)
    return [ "bin/edge", name, name.split("-").first, @ports[name].to_s, "#{@dir}/#{name}", "#{@dir}/none" ] unless name == "control"

    edges = EDGES.map { |edge| "#{edge}=#{edge.split('-').first}=#{url(edge)}" }.join(",")
    [ "bin/control", @ports["control"].to_s, "#{@dir}/control", "#{@dir}/none", url("origin"), edges ]
  end

  def start(name)
    @watchers[name] = Thread.new do
      until @closing
        pid = Process.spawn(@env, *command(name), chdir: ROOT, %i[out err] => [ "#{@dir}/log", "a" ])
        @lock.synchronize { @pids[name] = pid }
        Process.wait(pid)
        sleep @restart_after unless @closing
      end
    end
  end

  def start_all
    @ports.each_key { |name| start(name) }
    give_up_at = Flix.now + 20
    until @ports.keys.all? { |name| Flix::Http.get("#{url(name)}#{name == 'control' ? '/api/ops' : '/status'}") }
      raise "it doesn't start: #{File.read("#{@dir}/log")}" if Flix.now > give_up_at

      sleep 0.1
    end
  end

  def signal(name, signal) = Process.kill(signal, @lock.synchronize { @pids[name] })

  def close
    @closing = true
    @pids.each_value { |pid| Process.kill("KILL", pid) rescue nil }
    @watchers.each_value(&:join)
    FileUtils.rm_rf(@dir)
  end
end
