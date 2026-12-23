# A whole cluster in one process. Time stands still until a spec moves it, and the
# network breaks on command. Messages go through JSON, as they would for real.
class SimulatedCluster
  attr_reader :nodes, :config
  attr_accessor :now

  def initialize(dir, size: 5, **settings)
    @dir = dir
    @now = 1_000_000.0
    @config = KvStore::Config.default.to_h.merge(settings).then { |all| KvStore::Config.new(**all) }
    @nodes = {}
    ids = (1..size).map { |i| "n#{i}" }
    ids.each { |id| start(id) }
    @nodes.each_value { |node| node.found_cluster(ids.to_h { |id| [ id, id ] }) }
  end

  def [](id) = @nodes.fetch(id)

  def start(id)
    @nodes[id] = KvStore::Node.new(id:, dir: File.join(@dir, id), address: id, network: self, config: @config,
      storage_options: { memtable_bytes: 3000 }, time: -> { @now }, clock: -> { @now })
  end

  # The process is gone. What was only in memory is gone as well.
  def crash(id)
    finish
    @nodes.delete(id).close
  end

  def wipe(id)
    crash(id) if @nodes.key?(id)
    FileUtils.rm_rf(File.join(@dir, id))
  end

  def add(id)
    start(id).join((@nodes.keys - [ id ]).first)
  end

  # Nodes in different groups can't reach each other.
  def split(*groups)
    groups.each { |group| group.each { |id| @nodes[id].blocked = groups.flatten - group if @nodes[id] } }
  end

  def heal = @nodes.each_value { |node| node.blocked = [] }

  def call(from:, address:, op:, payload:)
    node = @nodes[address] or raise KvStore::Unreachable, "#{address} is down"
    JSON.parse(JSON.generate([ node.receive(from, op, JSON.parse(JSON.generate(payload))) ])).first
  end

  # Lets time go by, and every node do what it does in the background.
  def run(seconds, repair: true)
    (seconds * 2).ceil.times do
      @now += 0.5
      @nodes.values.shuffle.each do |node|
        node.gossip
        node.transition.step
        next unless repair

        node.handoff.step
        node.repair.step
      end
    end
  end

  def finish = @nodes.each_value { |node| node.coordinator.finish_background }

  def owners(key) = @nodes.values.first.membership.owners(KvStore::Position.partition(key))
  def holders(key) = @nodes.values.reject { |node| node.record(key).empty? }.map(&:id).sort

  # What every node has, for comparing.
  def contents(id) = @nodes[id].each_record.to_h { |key, record| [ key, record.versions.map(&:dot) ] }
end
