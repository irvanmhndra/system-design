RSpec.describe Raft::Storage::Disk do
  def open(**) = described_class.new(@dir, sync: false, **)
  def log = File.join(@dir, "log")
  def all(storage) = storage.entries(storage.snapshot_index + 1, storage.last_index - storage.snapshot_index)

  it "keeps term, vote and log" do
    storage = open
    storage.save_state(3, 2)
    storage.append(1, [ [ 1, nil ], [ 1, { "op" => "put" } ] ])
    storage.append(3, [ [ 3, { "op" => "cas" } ] ])
    storage.truncate(3)
    storage.append(3, [ [ 3, { "op" => "délete" } ] ])
    storage.sync
    storage.close
    storage = open
    expect([ storage.term, storage.vote, storage.last_index, storage.term_at(2), all(storage).last ]).to eq([ 3, 2, 3, 1, [ 3, { "op" => "délete" } ] ])
    expect { open }.to raise_error(Raft::Storage::Busy)
    expect { storage.append(5, []) }.to raise_error(ArgumentError)
  end

  it "cuts half a line at the end, and nothing else" do
    storage = open
    storage.append(1, Array.new(5) { |i| [ 1, { "n" => i } ] })
    storage.close
    whole = File.binread(log)
    [ 1, 7, 20 ].each do |missing|
      File.binwrite(log, whole[0...-missing])
      storage = open
      expect(storage.last_index).to eq(4)
      storage.append(5, [ [ 2, nil ] ])
      storage.close
      expect(File.binread(log)).to start_with(whole[0, whole.lines[0, 5].sum(&:bytesize)])
    end
    text = File.binread(log)
    text.setbyte(20, text.getbyte(20) ^ 1)
    File.binwrite(log, text)
    expect { open }.to raise_error(Raft::Storage::Damaged, /isn't the end/)
  end

  it "replaces the beginning by a snapshot" do
    storage = open
    storage.append(1, Array.new(10) { |i| [ i / 4 + 1, { "n" => i } ] })
    storage.compact(6, { "x" => 1 })
    expect([ storage.snapshot, storage.last_index, storage.term_at(6), storage.term_at(7) ]).to eq([ { "index" => 6, "term" => 2, "data" => { "x" => 1 } }, 10, 2, 2 ])
    expect { storage.entries(6, 1) }.to raise_error(ArgumentError)
    expect { storage.term_at(5) }.to raise_error(ArgumentError)
    storage.truncate(9)
    storage.close
    storage = open
    expect([ storage.snapshot_index, all(storage) ]).to eq([ 6, [ [ 2, { "n" => 6 } ], [ 2, { "n" => 7 } ] ] ])
    storage.restore({ "index" => 20, "term" => 5, "data" => nil })
    storage.append(21, [ [ 5, nil ] ])
    storage.close
    storage = open
    expect([ storage.snapshot_index, storage.last_index ]).to eq([ 20, 21 ])
  end

  it "doesn't mind dying between the snapshot and the log" do
    storage = open
    storage.append(1, Array.new(5) { [ 1, nil ] })
    storage.close
    before = File.binread(log)
    storage = open
    storage.compact(3, "s")
    storage.close
    File.binwrite(log, before) # the log was not rewritten yet
    storage = open
    expect([ storage.snapshot_index, storage.last_index ]).to eq([ 3, 5 ])
  end

  it "doesn't keep the old log after dying while taking a snapshot from the leader" do
    storage = open
    storage.append(1, Array.new(10) { [ 1, nil ] }) # term 1 from a leader that lost
    storage.close
    before = File.binread(log)
    storage = open
    storage.restore({ "index" => 5, "term" => 2, "data" => "s" })
    storage.close
    File.binwrite(log, before) # the log was not rewritten yet
    storage = open
    expect([ storage.snapshot_index, storage.last_index ]).to eq([ 5, 5 ])
  end

  it "doesn't start with a hole after the snapshot" do
    storage = open
    storage.append(1, Array.new(5) { [ 1, nil ] })
    storage.close
    lines = File.binread(log).lines
    File.binwrite(log, lines.values_at(0, 1, 3, 4).join)
    expect { open }.to raise_error(Raft::Storage::Damaged, /jumps/)
    File.binwrite(log, lines[1..].join)
    expect { open }.to raise_error(Raft::Storage::Damaged, /base/)
    File.binwrite(log, lines.values_at(0, 1, 3).join)
    expect { open }.to raise_error(Raft::Storage::Damaged, /jumps/)
    File.write(File.join(@dir, "snapshot"), "nonsense\n{}")
    expect { open }.to raise_error(Raft::Storage::Damaged, /snapshot/)
  end

  it "goes back to what was synced, in memory" do
    memory = Raft::Storage::Memory.new
    memory.append(1, [ [ 1, "a" ] ])
    memory.save_state(1, 1)
    memory.sync
    memory.append(2, [ [ 1, "b" ] ])
    memory.save_state(2, nil)
    memory.crash!
    expect([ memory.term, memory.vote, memory.last_index ]).to eq([ 1, 1, 1 ])
  end
end

RSpec.describe Raft::Store do
  def write(store, op, seq, client: "a", **fields) = store.apply({ "op" => op, "client" => client, "seq" => seq, **fields.transform_keys(&:to_s) })

  it "puts, compares and deletes, and does each once" do
    store = described_class.new
    expect(write(store, "cas", 1, key: "k", expect: nil, value: "a")).to eq({ "ok" => true })
    expect(write(store, "cas", 1, key: "k", expect: nil, value: "a")).to eq({ "ok" => true }) # again, the same answer
    expect(write(store, "cas", 1, client: "b", key: "k", expect: nil, value: "b")).to eq({ "ok" => false, "value" => "a" })
    expect(write(store, "put", 2, key: "k", value: "c")).to eq({ "ok" => true })
    expect(write(store, "cas", 1, key: "k", expect: "c", value: "d")).to include("error" => "old")
    expect(store.get("k")).to eq("c")
    expect(write(store, "delete", 3, key: "k")).to eq({ "ok" => true })
    expect(write(store, "delete", 4, key: "k")).to eq({ "ok" => false })
    expect(store.apply(nil)).to be_nil
    copy = described_class.new(JSON.parse(JSON.generate(store.dump)))
    expect(copy.digest).to eq(store.digest)
    expect(write(copy, "delete", 4, key: "k")).to eq({ "ok" => false })
  end

  it "forgets the client that was quiet longest" do
    stub_const("Raft::Store::SESSIONS", 2)
    store = described_class.new
    write(store, "put", 1, client: "a", key: "x", value: "1")
    write(store, "put", 1, client: "b", key: "x", value: "2")
    write(store, "put", 2, client: "a", key: "x", value: "3")
    write(store, "put", 1, client: "c", key: "x", value: "4")
    expect(store.dump["sessions"].map(&:first)).to eq(%w[a c])
  end
end
