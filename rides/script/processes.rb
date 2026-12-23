require "bundler/setup"
require "tmpdir"
require_relative "../lib/rides"

# The shards, the wallet, the engine and workers as processes, to kill and freeze. Like
# bin/cluster, it starts what died again after restart_after seconds.
class Processes
  ROOT = File.expand_path("..", __dir__)
  attr_reader :dir, :ports

  def initialize(first_port, workers: %w[a b c], env: {}, restart_after: 1.5)
    @ports = Rides::SHARDS.each_with_index.to_h { |name, i| [ name, first_port + i ] }.merge("engine" => first_port + 4, "wallet" => first_port + 5)
    @workers = workers
    @env = env
    @restart_after = restart_after
    @dir = Dir.mktmpdir("rides")
    @pids = {}
    @watchers = {}
    @stopping = {}
    @lock = Mutex.new
  end

  def names = Rides::SHARDS + %w[wallet engine] + @workers.map { |name| "worker #{name}" }
  def address(name) = "127.0.0.1:#{@ports.fetch(name)}"
  def shards = Rides::SHARDS.map { |name| address(name) }.join(",")

  def command(name)
    case name
    when "engine" then [ "bin/engine", @ports["engine"].to_s, "#{@dir}/engine" ]
    when "wallet" then [ "bin/wallet", @ports["wallet"].to_s, "#{@dir}/wallet" ]
    when /\Aworker (\w+)\z/ then [ "bin/worker", $1, address("engine"), shards, address("wallet") ]
    else [ "bin/shard", name, @ports.fetch(name).to_s, "#{@dir}/#{name}" ]
    end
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
    names.each { |name| start(name) }
    give_up_at = Rides.now + 15
    sleep 0.1 until (Rides::SHARDS + %w[engine wallet]).all? { |name| up?(name) } || (Rides.now > give_up_at && raise("it doesn't start: #{File.read("#{@dir}/log")}"))
  end

  def ask(name, request, timeout: 2)
    connection = Rides::Connection.new("127.0.0.1", @ports.fetch(name), timeout:)
    connection.call(request)
  rescue Rides::Refused, *Rides::Connection::FAILURES
    nil
  ensure
    connection&.close
  end

  def up?(name) = !ask(name, { "api" => { "engine" => "overview", "wallet" => "ledger" }.fetch(name, "status") }, timeout: 0.5).nil?
  def pid(name) = @lock.synchronize { @pids[name] }
  def signal(name, signal) = Process.kill(signal, pid(name))
  def kill(name) = signal(name, "KILL") # the watcher starts it again

  def stop(name)
    @stopping[name] = true
    pid = pid(name)
    Process.kill("CONT", pid) rescue nil
    Process.kill("KILL", pid) rescue nil
    @watchers[name].join
  end

  def close = names.each { |name| stop(name) }
end
