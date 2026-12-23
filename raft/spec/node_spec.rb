# Single rules of Raft, with every message in hand.
RSpec.describe Raft::Node do
  def cluster(*logs, term: 0)
    @storages = logs.each_with_index.to_h do |log, i|
      storage = Raft::Storage::Memory.new
      storage.append(1, log) unless log.empty?
      storage.save_state(term, nil)
      storage.sync
      [ i + 1, storage ]
    end
    @storages.each_key { |id| boot(id) }
  end

  def boot(id)
    @nodes ||= {}
    @nodes[id] = described_class.new(id, @storages.keys, @storages[id], random: Random.new(id))
  end

  def deliver(message) = @nodes[message["to"]].step(JSON.parse(JSON.generate(message)))

  # Until nobody has anything more to say. drop: which messages get lost.
  def flow(drop: ->(_) { false })
    200.times do
      messages = @nodes.values.flat_map(&:messages!)
      return if messages.empty?

      messages.each { |message| deliver(message) unless drop.(message) }
    end
    raise "they never stop talking"
  end

  def elect(id, **)
    @nodes[id].tick until @nodes[id].role != :follower
    flow(**)
    expect(@nodes[id]).to be_leader
    @nodes[id]
  end

  def leader = @nodes[1]
  def x = [ 1, "x" ]

  it "commits an entry of an older term only together with one of its own" do
    cluster([ x ], [ x ], [], term: 1)
    elect(1, drop: ->(message) { message["type"] == "append" })
    reply = { "type" => "append_reply", "from" => 2, "to" => 1, "term" => 2, "success" => true, "index" => 0 }
    deliver(reply.merge("match" => 1))
    expect(leader.commit).to eq(0) # on two of three, and still it could be replaced
    deliver(reply.merge("match" => 2))
    expect(leader.commit).to eq(2)
  end

  it "commits what a new leader has, before any client asks for something" do
    cluster([ x ], [ x ], [ x ], term: 1)
    elect(1)
    expect(leader.commit).to eq(2)
    leader.tick # the others learn it with the next message
    flow
    expect(@nodes.values.map(&:commit)).to eq([ 2, 2, 2 ])
    leader.read(:r)
    flow
    expect(leader.ready_reads!).to eq([ [ :r, 2 ] ])
  end

  it "remembers its vote after a crash" do
    cluster([], [], [])
    vote = { "type" => "vote", "to" => 3, "term" => 1, "last_index" => 0, "last_term" => 0 }
    deliver(vote.merge("from" => 1))
    @storages[3].sync
    @storages[3].crash!
    boot(3)
    @nodes[3].messages!
    deliver(vote.merge("from" => 2))
    expect(@nodes[3].messages!.map { |message| message["granted"] }).to eq([ false ])
  end

  it "commits only what it knows is the leader's" do
    cluster([ x, x, x ], [], [], term: 1)
    deliver({ "type" => "append", "from" => 2, "to" => 1, "term" => 2, "prev_index" => 1, "prev_term" => 1, "entries" => [], "commit" => 3 })
    expect(@nodes[1].commit).to eq(1) # 2 and 3 may be another leader's
    deliver({ "type" => "heartbeat", "from" => 2, "to" => 1, "term" => 2, "commit" => 9, "ctx" => 0 })
    expect(@nodes[1].commit).to eq(3)
  end

  it "answers a read only after a heartbeat sent after it" do
    cluster([], [], [])
    elect(1)
    leader.tick
    before = leader.messages!
    leader.read(:r)
    after = leader.messages!
    before.each { |message| deliver(message) }
    flow
    expect(leader.ready_reads!).to eq([])
    after.each { |message| deliver(message) }
    flow
    expect(leader.ready_reads!).to eq([ [ :r, 1 ] ])
  end

  it "fails its reads when it stops leading" do
    cluster([], [], [])
    elect(1)
    leader.read(:r)
    leader.messages!
    deliver({ "type" => "heartbeat", "from" => 2, "to" => 1, "term" => 9, "commit" => 0, "ctx" => 0 })
    expect([ leader.role, leader.ready_reads! ]).to eq([ :follower, [ [ :r, nil ] ] ])
  end

  it "sends a follower that doesn't answer one message, not one per write" do
    cluster([], [], [])
    elect(1, drop: ->(message) { message["to"] == 3 && message["type"] == "append" })
    3.times do
      leader.propose("w")
      leader.replicate
    end
    expect(leader.messages!.count { |message| message["to"] == 3 }).to eq(0)
  end

  it "catches up a follower that lost something, without new writes" do
    cluster([], [], [])
    elect(1)
    leader.propose("w")
    leader.replicate
    flow(drop: ->(message) { message["to"] == 3 && message["type"] == "append" })
    expect(@storages[3].last_index).to eq(1)
    3.times do
      leader.tick
      flow
    end
    expect(@storages[3].last_index).to eq(2)
  end
end
