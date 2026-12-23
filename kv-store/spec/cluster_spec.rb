RSpec.describe "A cluster of five" do
  let(:cluster) { SimulatedCluster.new(@dir) }
  let(:owners) { cluster.owners("cart") }
  let(:others) { cluster.nodes.keys - owners }

  def coordinator(id) = cluster[id].coordinator
  def read(id, key = "cart", **options) = coordinator(id).read(key, **options)
  def write(id, value, key: "cart", **options) = coordinator(id).write(key, value:, **options)
  def values(id, key = "cart") = cluster[id].record(key).values

  after { cluster.finish }

  it "keeps three copies, and every node can answer" do
    write("n1", "milk")
    cluster.finish
    expect(cluster.holders("cart")).to eq(owners.sort)
    expect(cluster.nodes.keys.map { |id| read(id).values }).to all(eq([ "milk" ]))
  end

  describe "two people writing at once" do
    it "keeps both until someone who has seen both decides" do
      seen = write("n1", "milk").context
      write("n2", "milk, eggs", context: seen)
      write("n3", "milk, rice", context: seen)
      found = read("n4")
      expect(found.values).to contain_exactly("milk, eggs", "milk, rice")
      write("n4", "milk, eggs, rice", context: found.context)
      expect(read("n5").values).to eq([ "milk, eggs, rice" ])
    end

    it "stops someone who never reads from adding versions forever" do
      50.times { |i| write("n1", i) }
      expect { write("n1", "one too many") }.to raise_error(KvStore::TooManySiblings)
      write("n1", "fine", context: read("n1").context)
      expect(read("n1").values).to eq([ "fine" ])
    end
  end

  describe "with nodes down" do
    it "lets others step in, and they give the keys back later" do
      cluster.crash(owners[0])
      cluster.crash(owners[1])
      write(others[0], "milk")
      cluster.finish
      expect(cluster.holders("cart")).to eq([ owners[2], *others ].sort)

      cluster.start(owners[0])
      cluster.start(owners[1])
      cluster.run(10)
      expect(cluster.holders("cart")).to eq(owners.sort)
      expect(owners.map { |id| values(id) }).to all(eq([ "milk" ]))
    end

    it "refuses when strict, and writes nothing" do
      cluster.crash(owners[0])
      cluster.crash(owners[1])
      cluster.run(4)
      expect { write(others[0], "milk", strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
      expect { read(others[0], strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
      expect(cluster.holders("cart")).to be_empty
    end

    it "asks someone else when a disk returns garbage" do
      write("n1", "milk")
      cluster.finish
      allow(cluster[owners[0]].storage).to receive(:get).and_raise(KvStore::SSTable::Corrupt)
      expect(read(owners[0]).values).to eq([ "milk" ])
    end
  end

  it "doesn't count a node whose disk can't confirm" do
    allow(cluster[owners[0]].storage).to receive(:sync).and_raise(Errno::EIO)
    allow(cluster[owners[1]].storage).to receive(:sync).and_raise(Errno::EIO)
    expect { write(owners[0], "milk", strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
    expect { write(owners[2], "milk", strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
  end

  # R + W > N only promises something when both ask the same three nodes.
  it "can read something old after a sloppy write, but not after a strict one" do
    write("n1", "old")
    cluster.finish
    cluster.split([ owners[0], *others ], owners[1..])
    seen = cluster[owners[0]].record("cart").context
    write(others[0], "new", context: seen)
    expect(read(owners[1]).values).to eq([ "old" ])
    cluster.run(4, repair: false)
    expect { write(others[0], "newer", context: seen, strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
    write(owners[1], "strict", context: seen, strict: true)

    cluster.heal
    cluster.run(15)
    expect(read(owners[1]).values).to contain_exactly("new", "strict")
  end

  describe "repair" do
    before do
      write("n1", "old")
      cluster.finish
      cluster.crash(owners[0])
      seen = read(others[0]).context
      cluster.nodes.each_value { |node| node.membership.suspect(others[1]) && node.membership.suspect(owners[0]) }
      write(owners[1], "new", context: seen)
      cluster.finish
      cluster.start(owners[0])
      expect(values(owners[0])).to eq([ "old" ])
    end

    it "happens when someone reads" do
      cluster.now += 2 # nobody is suspected any more
      read(owners[1])
      cluster.finish
      expect(values(owners[0])).to eq([ "new" ])
    end

    it "happens without anyone reading" do
      cluster.run(20)
      expect(values(owners[0])).to eq([ "new" ])
    end
  end

  it "fills an empty disk, and sends only what is different" do
    300.times { |i| write("n1", i, key: "key#{i}") }
    cluster.finish
    before = cluster.contents("n2")
    table = cluster["n1"].membership.table
    cluster.wipe("n2")
    cluster.start("n2").found_cluster(table.transform_values { |member| member["address"] })
    cluster.run(30)
    expect(cluster.contents("n2")).to eq(before)

    shared = 256.times.select { |partition| %w[n1 n2].all? { |id| cluster["n1"].keeps?(partition, id) } }
    expect(cluster["n1"].repair.sync("n2", shared)).to eq(0)
    key = 300.times.map { |i| "key#{i}" }.find { |name| shared.include?(KvStore::Position.partition(name)) }
    changed = cluster["n1"].record(key).write(dot: [ "x", 1 ], context: {}, value: 1, deleted: false, at: 0)
    cluster["n1"].merge_all(key => changed.to_h_list)
    expect(cluster["n1"].repair.sync("n2", shared)).to eq(1)
  end

  describe "deleting" do
    it "isn't undone by a node that was away" do
      write("n1", "milk")
      cluster.finish
      cluster.crash(owners[0])
      coordinator(others[0]).write("cart", deleted: true, context: read(others[0]).context)
      cluster.finish
      cluster.start(owners[0])
      cluster.run(20)
      expect(read("n1").values).to be_empty
      expect(values(owners[0])).to be_empty
    end

    it "is forgotten after the grace period, everywhere" do
      seen = write("n1", "milk").context
      coordinator("n1").write("cart", deleted: true, context: seen)
      cluster.finish
      cluster.nodes.each_value(&:purge)
      expect(cluster.holders("cart").size).to eq(3)

      cluster.now += 11 * 86_400
      expect(cluster[owners[0]].purge).to eq(1)
      cluster[owners[0]].merge_all("cart" => cluster[owners[1]].record("cart").to_h_list)
      expect(cluster.holders("cart").size).to eq(2) # the others don't bring it back
      cluster.nodes.each_value(&:purge)
      expect(cluster.holders("cart")).to be_empty
      expect(cluster[owners[0]].stats["keys"]).to eq(0)
    end
  end

  describe "giving a key back" do
    let(:helper) { cluster[others[0]] }

    before do
      write("n1", "milk")
      cluster.finish
      helper.merge_all("cart" => cluster[owners[0]].record("cart").to_h_list)
    end

    it "waits until every owner has confirmed" do
      cluster[owners[2]].blocked = [ helper.id ] # looks alive, but doesn't answer
      expect(helper.handoff.step).to eq(0)
      expect(values(helper.id)).to eq([ "milk" ])
      cluster.heal
      cluster.now += 2
      expect(helper.handoff.step).to eq(1)
      expect(values(helper.id)).to be_empty
    end

    it "keeps it when it has changed in the meantime" do
      confirmed = [ [ "cart", helper.record("cart") ] ]
      helper.receive("n1", "write", "key" => "cart", "value" => "eggs", "deleted" => false, "context" => {})
      expect(helper.forget(confirmed)).to eq(0)
      expect(values(helper.id)).to contain_exactly("milk", "eggs")
    end
  end

  # n4 kept a key for someone, gave it back, and keeps it once more. If it went on
  # as the same writer, "seen everything of n4 up to 2" would wrongly include 1.
  it "doesn't confuse the writes of a node that stepped in twice" do
    helper = others[0]
    cluster.split([ helper ], cluster.nodes.keys - [ helper ])
    cluster.run(4, repair: false)
    write(helper, "first", w: 1)
    cluster.finish
    cluster.heal
    cluster.run(10)
    expect(values(helper)).to be_empty

    cluster.split([ helper ], cluster.nodes.keys - [ helper ])
    cluster.run(4, repair: false)
    seen = write(helper, "second", w: 1).context
    write(helper, "second, changed", w: 1, context: seen)
    cluster.finish
    cluster.heal
    cluster.run(10)
    expect(read("n1").values).to contain_exactly("first", "second, changed")
  end

  describe "membership" do
    it "notices a dead node through gossip, and that it's back" do
      cluster.crash("n3")
      cluster.run(8)
      expect(cluster["n1"].membership.alive?("n3")).to be(false)
      expect(cluster["n1"].membership.status("n3")).to eq("normal") # still owns its keys
      cluster.start("n3")
      cluster.run(5)
      expect(cluster["n1"].membership.alive?("n3")).to be(true)
    end

    it "moves keys to a new node, which answers reads only when it has them" do
      300.times { |i| write("n1", i, key: "key#{i}") }
      cluster.add("n6")
      cluster.run(1.5)
      expect(cluster["n1"].membership.pending(KvStore::Position.partition(moving))).to eq([ "n6" ])
      expect(cluster.owners(moving)).not_to include("n6")
      write("n2", "written meanwhile", key: moving, context: read("n2", moving).context)
      cluster.finish
      expect(values("n6", moving)).to eq([ "written meanwhile" ])

      cluster.run(15)
      expect(cluster["n1"].membership.status("n6")).to eq("normal")
      expect(cluster["n6"].stats["keys"]).to be_between(80, 220)
      expect(cluster.nodes.values.sum { |node| node.stats["keys"] }).to eq(900) # the old owners let go
      expect(300.times.map { |i| read("n6", "key#{i}", r: 1).values.size }).to all(eq(1))
    end

    it "has copied everything at the moment it starts to answer" do
      300.times { |i| write("n1", i, key: "key#{i}") }
      cluster.finish
      cluster.add("n6")
      cluster.run(10, repair: false)
      expect(cluster["n6"].membership.status).to eq("normal")
      mine = 300.times.select { |i| cluster.owners("key#{i}").include?("n6") }
      expect(mine.map { |i| values("n6", "key#{i}") }).to eq(mine.map { |i| [ i ] })
    end

    # Two old owners aren't enough: one of them is about to hand its part over.
    it "wants one more confirmation while a node is joining" do
      cluster.add("n6")
      cluster.run(2)
      now, soon = cluster.owners(moving), KvStore::Ring.new(cluster.nodes.keys).owners(KvStore::Position.partition(moving), 3)
      stays = (now & soon).first
      cluster.crash("n6")
      cluster.crash(stays)
      expect { write((now - [ stays ]).first, "milk", key: moving, strict: true) }.to raise_error(KvStore::NotEnoughReplicas)
    end

    def moving
      ring = KvStore::Ring.new(%w[n1 n2 n3 n4 n5 n6])
      300.times.map { |i| "key#{i}" }.find { |key| ring.owners(KvStore::Position.partition(key), 3).include?("n6") }
    end

    it "lets a node leave without losing a copy" do
      200.times { |i| write("n1", i, key: "key#{i}") }
      cluster["n5"].leave
      cluster.run(20)
      expect(cluster["n1"].membership.status("n5")).to eq("left")
      expect(cluster["n5"].stats["keys"]).to eq(0)
      expect(cluster.nodes.values.sum { |node| node.stats["keys"] }).to eq(600)
    end

    it "makes new copies after a dead node was removed" do
      200.times { |i| write("n1", i, key: "key#{i}") }
      cluster.finish
      expect { cluster["n1"].remove("n5") }.to raise_error(KvStore::BadRequest)
      cluster.wipe("n5")
      cluster.run(4)
      cluster["n1"].remove("n5")
      cluster.run(40)
      expect(cluster.nodes.values.sum { |node| node.stats["keys"] }).to eq(600)
    end

    it "allows one change at a time" do
      cluster.add("n6")
      expect { cluster.add("n7") }.to raise_error(KvStore::BadRequest, /n6 is still joining/)
    end
  end
end
