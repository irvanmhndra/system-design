# Five nodes, a network that loses, doubles, delays and splits, and crashes at any
# moment. No threads and no clock: the same seed tells the same story.
class World
  Machine = Struct.new(:digest) do
    def apply(command) = self.digest = Digest::SHA256.hexdigest("#{digest}#{command}")[0, 12]
  end

  attr_reader :nodes, :committed, :elections, :served, :storages, :time

  def initialize(seed, size: 5, compact: 15, drop: 0.05, duplicate: 0.02, crash: 0.0003, jitter: true, **options)
    @random = Random.new(seed)
    @ids = (1..size).to_a
    @options = options
    @compact = compact
    @drop = drop
    @duplicate = duplicate
    @crash = crash
    @jitter = jitter
    @storages = @ids.to_h { |id| [ id, Raft::Storage::Memory.new ] }
    @nodes = {}
    @machines = {}
    @commits = {}
    @was_leader = {}
    @net = []
    @time = 0
    @count = 0
    @down = Set.new
    @cut = Set.new
    @leaders = {}
    @committed = {}
    @digests = { 0 => "" }
    @top = 0
    @reads = {}
    @pending = {}
    @served = 0
    @elections = 0
    @number = 0
    @ids.each { |id| boot(id) }
  end

  def up = @ids - @down.to_a
  def leader = up.map { |id| @nodes[id] }.select(&:leader?).max_by(&:term)
  def problem(text) = raise("time #{@time}: #{text}")

  def boot(id)
    storage = @storages[id]
    @nodes[id] = Raft::Node.new(id, @ids, storage, election: 10, heartbeat: 1, random: Random.new(@random.rand(1 << 30)), **@options)
    @machines[id] = Machine.new(storage.snapshot["data"] || "")
    problem("the snapshot of #{id} isn't what was applied") unless @digests[storage.snapshot_index] == @machines[id].digest
    @commits[id] = @nodes[id].commit
    @was_leader[id] = false
    @pending.delete_if { |_, (who, _)| who == id }
  end

  def crash(id)
    @storages[id].crash!
    @down << id
  end

  def restart(id)
    @down.delete(id)
    boot(id)
  end

  def isolate(group) = @cut = Set.new(group.product(@ids - group) + (@ids - group).product(group))
  def cut_link(a, b) = @cut.merge([ [ a, b ], [ b, a ] ])
  def heal = @cut.clear

  def post(message)
    return if @random.rand < @drop

    copies = @random.rand < @duplicate ? 2 : 1
    copies.times do
      delay = !@jitter ? 1 : @random.rand < 0.05 ? @random.rand(5..25) : @random.rand(0..2)
      @net << [ @time + delay, @count += 1, message ]
    end
  end

  def deliver(message)
    to, from = message.values_at("to", "from")
    return if @down.include?(to) || @cut.include?([ from, to ])

    @nodes[to].step(JSON.parse(JSON.generate(message)))
    after(to)
  end

  # What a server does after each input, and what must always be true.
  def after(id)
    node = @nodes[id]
    node.replicate
    return crash(id) if @random.rand < @crash # before the disk had it

    if (snapshot = node.restore!)
      @machines[id] = Machine.new(snapshot["data"])
      problem("#{id} got a snapshot unlike what was applied") unless @digests[snapshot["index"]] == snapshot["data"]
    end
    @storages[id].sync
    node.messages!.each { |message| post(message) }
    node.committed_entries!.each do |index, term, command|
      known = @committed[index] ||= [ term, command ]
      problem("#{id} applies #{[ term, command ]} at #{index}, where #{known} was applied") unless known == [ term, command ]
      digest = @machines[id].apply(command)
      problem("#{id} is in another state after #{index}") unless (@digests[index] ||= digest) == digest
      @top = [ @top, index ].max
    end
    problem("the commit of #{id} went back") if node.commit < @commits[id]
    @commits[id] = node.commit
    node.ready_reads!.each { |ctx, index| @pending[ctx] = [ id, index ] if index }
    @pending.delete_if do |ctx, (who, index)|
      next false unless who == id && node.applied >= index
      problem("a read on #{id} saw #{node.applied}, but #{@reads[ctx]} was applied before it began") if node.applied < @reads[ctx]

      @served += 1
    end
    check_leader(node)
    node.compact(node.applied, @machines[id].digest) if node.applied - @storages[id].snapshot_index >= @compact && @random.rand < 0.3
  end

  def check_leader(node)
    if node.leader? && !@was_leader[node.id]
      other = @leaders[node.term]
      problem("two leaders in term #{node.term}: #{other} and #{node.id}") if other && other != node.id
      @leaders[node.term] = node.id
      @elections += 1
      storage = @storages[node.id]
      @committed.each do |index, entry|
        next if index <= storage.snapshot_index
        problem("leader #{node.id} of term #{node.term} lacks the committed #{index}") unless index <= storage.last_index && storage.entries(index, 1) == [ entry ]
      end
    end
    @was_leader[node.id] = node.leader?
  end

  def run(steps, faults: true, load: true)
    steps.times do
      @time += 1
      up.each do |id|
        next if @down.include?(id) || (@jitter && @random.rand < 0.1) # clocks that don't run quite alike

        @nodes[id].tick
        after(id)
      end
      due, @net = @net.partition { |at, _, _| at <= @time }
      due.shuffle(random: @random).each { |_, _, message| deliver(message) }
      if load
        2.times { propose(@random.rand < 0.8 ? leader&.id : up.sample(random: @random)) }
        read if @random.rand < 0.5
      end
      chaos if faults
    end
  end

  def propose(id, command = "w#{@number += 1}")
    return if id.nil? || !@nodes[id].leader?

    @nodes[id].propose(command)
    after(id)
  end

  def read
    id = (@random.rand < 0.8 ? leader&.id : nil) || up.sample(random: @random) or return
    ctx = @number += 1
    @reads[ctx] = @top
    @nodes[id].read(ctx)
    after(id)
  rescue Raft::Refused
    nil
  end

  def chaos
    dice = @random.rand
    if dice < 0.002 then up.sample(random: @random)&.then { |id| crash(id) }
    elsif dice < 0.014 then @down.to_a.sample(random: @random)&.then { |id| restart(id) }
    elsif dice < 0.019 then isolate(@ids.sample(@random.rand(1..2), random: @random))
    elsif dice < 0.027 then heal
    end
  end

  # Everybody back, nothing goes wrong any more: they must agree, and go on.
  def settle
    heal
    @down.to_a.each { |id| restart(id) }
    @crash = 0
    run(300, faults: false)
    leading = leader or problem("no leader after everything healed")
    marker = "end#{@number += 1}"
    propose(leading.id, marker)
    run(100, faults: false, load: false) # quiet, so everybody can catch up
    problem("not everybody applied #{marker}") unless @nodes.values.map(&:applied).uniq.size == 1 && @committed.values.include?([ leading.term, marker ])
    problem("they differ") unless @machines.values.map(&:digest).uniq.size == 1
  end
end

RSpec.describe "Raft, simulated" do
  it "elects one leader and commits" do
    world = World.new(1, drop: 0, crash: 0)
    world.run(60, faults: false)
    expect(world.leader).not_to be_nil
    expect(world.committed.size).to be > 50
    expect(world.served).to be > 10
  end

  [ {}, {}, {}, { size: 3 }, { pre_vote: false }, { check_quorum: false } ].each_with_index do |options, i|
    it "never loses what was committed, chaos #{i + 1} #{options}" do
      seed = RSpec.configuration.seed * 10 + i
      world = World.new(seed, **options)
      error = begin
        world.run(2000)
        world.settle
      rescue RuntimeError => e
        e
      end
      expect(error).to be_nil, "seed #{seed}: #{error&.message}"
      expect(world.committed.size).to be > 200
      expect(world.served).to be > 50
      expect(world.elections).to be > 3
    end
  end

  def leader_after(world, steps)
    world.run(steps, faults: false)
    world.leader
  end

  it "doesn't let a node that was cut off disturb everybody when it comes back" do
    [ true, false ].map do |pre_vote|
      world = World.new(7, drop: 0, crash: 0, pre_vote:)
      leading = leader_after(world, 50)
      term = leading.term
      away = (1..5).find { |id| id != leading.id }
      world.isolate([ away ])
      world.run(300, faults: false)
      term_away = world.nodes[away].term
      world.heal
      world.run(100, faults: false)
      [ term_away - term, world.leader.term == term ]
    end.then do |(with_terms, with_kept), (without_terms, without_kept)|
      expect([ with_terms, with_kept ]).to eq([ 0, true ])
      expect(without_terms).to be > 5
      expect(without_kept).to be(false)
    end
  end

  it "elects a leader even when every clock and message is alike" do
    world = World.new(5, drop: 0, duplicate: 0, crash: 0, jitter: false)
    world.run(100, faults: false, load: false)
    expect(world.leader).not_to be_nil
  end

  it "keeps its leader when only one link to it breaks" do
    world = World.new(9, drop: 0, crash: 0)
    leading = leader_after(world, 50)
    term = leading.term
    world.run(30, faults: false, load: false) # everybody has everything
    world.cut_link(leading.id, (1..5).find { |id| id != leading.id })
    world.run(300, faults: false, load: false) # no writes: its log stays as good as anybody's
    expect([ world.leader.id, world.leader.term ]).to eq([ leading.id, term ])
  end

  it "makes a leader that is cut off step down" do
    world = World.new(3, drop: 0, crash: 0)
    old = leader_after(world, 50)
    world.isolate([ old.id ])
    world.run(25, faults: false)
    expect(old.leader?).to be(false) # within about one election timeout
    world.run(30, faults: false)
    expect(world.leader.term).to be > old.term
  end
end
