require "bundler/setup"
require "tmpdir"
require_relative "../lib/transactions"

# Three shards and a coordinator as processes, to kill and freeze. Like bin/cluster,
# it starts what died again after restart_after seconds.
class Processes
  ROOT = File.expand_path("..", __dir__)
  attr_reader :dir

  def initialize(first_port, env: {}, restart_after: 1.5)
    @ports = Array.new(4) { |i| first_port + i }
    @env = env
    @restart_after = restart_after
    @dir = Dir.mktmpdir("transactions")
    @pids = {}
    @watchers = {}
    @stopping = {}
    @lock = Mutex.new
  end

  def coordinator = "127.0.0.1:#{@ports[3]}"
  def shards = @ports.first(3).map { |port| "127.0.0.1:#{port}" }

  def command(name)
    return [ "bin/coordinator", @ports[3].to_s, "#{@dir}/coordinator", shards.join(",") ] if name == :coordinator

    [ "bin/shard", name.to_s, @ports[name].to_s, "#{@dir}/shard-#{name}", coordinator ]
  end

  def start(name)
    @stopping[name] = false
    @watchers[name] = Thread.new do
      loop do
        pid = Process.spawn(@env, *command(name), chdir: ROOT, %i[out err] => [ "#{@dir}/log", "a" ])
        @lock.synchronize { @pids[name] = pid }
        Process.wait(pid)
        break if @stopping[name]

        sleep @restart_after
        break if @stopping[name]
      end
    end
  end

  def start_all
    [ 0, 1, 2, :coordinator ].each { |name| start(name) }
    give_up_at = Transactions.now + 15
    sleep 0.1 until up?(:coordinator) && (0..2).all? { |i| up?(i) } || (Transactions.now > give_up_at && raise("it doesn't start: #{File.read("#{@dir}/log")}"))
  end

  def ask(name, request)
    port = name == :coordinator ? @ports[3] : @ports[name]
    connection = Transactions::Connection.new("127.0.0.1", port, timeout: 0.5)
    connection.call(request)
  rescue Transactions::Refused, *Transactions::Connection::FAILURES
    nil
  ensure
    connection&.close
  end

  def up?(name) = !ask(name, { "api" => name == :coordinator ? "overview" : "status" }).nil?
  def pid(name) = @lock.synchronize { @pids[name] }
  def signal(name, signal) = Process.kill(signal, pid(name))

  def stop(name, signal = "TERM")
    @stopping[name] = true
    pid = pid(name)
    Process.kill("CONT", pid) rescue nil
    Process.kill(signal, pid) rescue nil
    @watchers[name].join
  end

  def kill(name) = signal(name, "KILL") # the watcher starts it again

  def close = [ 0, 1, 2, :coordinator ].each { |name| stop(name, "KILL") }
end
