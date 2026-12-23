require "bundler/setup"
require "tmpdir"
require_relative "../lib/mini_kafka"

# A cluster of real processes, to kill.
class Processes
  ROOT = File.expand_path("..", __dir__)
  attr_reader :dir

  def initialize(first_port)
    @port = first_port # the controller; the brokers have the next three
    @dir = Dir.mktmpdir("kafka")
    @pids = {}
  end

  def addresses = (1..3).map { |id| "127.0.0.1:#{@port + id}" }.join(",")

  def start(name)
    command = name == :controller ? [ "bin/controller", @port, "#{@dir}/controller" ] : [ "bin/broker", name, @port + name, @port, "#{@dir}/#{name}" ]
    @pids[name] = Process.spawn(*command.map(&:to_s), chdir: ROOT, %i[out err] => [ "#{@dir}/log", "a" ])
  end

  def start_all
    start(:controller)
    (1..3).each { |id| start(id) }
    give_up_at = MiniKafka.now + 15
    until (MiniKafka::Cluster.new(addresses).metadata["brokers"].size == 3 rescue false)
      raise "it doesn't start: #{File.read("#{@dir}/log")}" if MiniKafka.now > give_up_at

      sleep 0.1
    end
  end

  def signal(name, signal) = Process.kill(signal, @pids.fetch(name))

  def stop(name, signal = "TERM")
    pid = @pids.delete(name) or return
    Process.kill("CONT", pid)
    Process.kill(signal, pid)
    Process.wait(pid)
  end

  def close(signal = "TERM") = @pids.keys.each { |name| stop(name, signal) }
end
