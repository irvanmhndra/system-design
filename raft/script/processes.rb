require "bundler/setup"
require "tmpdir"
require_relative "../lib/raft"

# A cluster of real processes, to kill, freeze and cut off.
class Processes
  ROOT = File.expand_path("..", __dir__)
  attr_reader :dir

  def initialize(first_port, size: 5, env: {})
    @ports = Array.new(size) { |i| first_port + i }
    @env = env
    @dir = Dir.mktmpdir("raft")
    @pids = {}
  end

  def ids = (1..@ports.size).to_a
  def addresses = @ports.map { |port| "127.0.0.1:#{port}" }.join(",")
  def running?(id) = @pids.key?(id)

  def start(id)
    peers = ids.map { |one| "#{one}=127.0.0.1:#{@ports[one - 1]}" }.join(",")
    @pids[id] = Process.spawn(@env, "bin/node", id.to_s, @ports[id - 1].to_s, peers, "#{@dir}/#{id}", chdir: ROOT, %i[out err] => [ "#{@dir}/log", "a" ])
  end

  def start_all
    ids.each { |id| start(id) }
    give_up_at = Raft.now + 15
    sleep 0.1 until leader || (Raft.now > give_up_at && raise("no leader: #{File.read("#{@dir}/log")}"))
  end

  def ask(id, request)
    connection = Raft::Connection.new("127.0.0.1", @ports[id - 1], timeout: 0.5)
    connection.call(request)
  rescue Raft::Refused, *Raft::Connection::FAILURES
    nil
  ensure
    connection&.close
  end

  def statuses = ids.map { |id| Thread.new { ask(id, { "api" => "status" }) } }.map(&:value).compact
  def leader = statuses.select { |one| one["role"] == "leader" }.max_by { |one| one["term"] }&.fetch("id")
  def block(id, peers) = ask(id, { "api" => "block", "peers" => peers })
  def isolate(group) = ids.each { |id| block(id, group.include?(id) ? ids - group : group) }
  def heal = ids.each { |id| block(id, []) }
  def signal(id, signal) = Process.kill(signal, @pids.fetch(id))

  def stop(id, signal = "TERM")
    pid = @pids.delete(id) or return
    Process.kill("CONT", pid)
    Process.kill(signal, pid)
    Process.wait(pid)
  end

  def close(signal = "TERM") = @pids.keys.each { |id| stop(id, signal) }
end
