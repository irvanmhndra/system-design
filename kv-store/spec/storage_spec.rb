RSpec.describe KvStore::Storage do
  def open_storage(**options) = described_class.new(@dir, memtable_bytes: 2000, **options)

  def reopen(storage)
    storage.close
    open_storage
  end

  it "gives the same answers as a Hash, through flushes, merges and restarts" do
    storage = open_storage
    model = {}
    2000.times do |i|
      key = "key#{rand(150)}"
      case rand(10)
      when 0..6 then storage.put(key, model[key] = "value #{i} é".b)
      when 7..8 then storage.delete(key) && model.delete(key)
      else
        storage.compact if rand < 0.3
        storage = reopen(storage) if rand < 0.05
      end
      other = "key#{rand(150)}"
      expect(storage.get(other)).to eq(model[other])
    end
    expect(storage.each.to_a).to eq(model.sort)
    from, to = [ "key#{rand(150)}", "key#{rand(150)}" ].sort
    expect(storage.each(from, to).to_a).to eq(model.select { |key, _| key >= from && key < to }.sort)
  end

  it "merges tables while others read and write" do
    storage = open_storage
    200.times { |i| storage.put(format("%03d", i), "old") }
    writer = Thread.new { 1500.times { |i| storage.put(format("%03d", i % 200), "new") } }
    merges = Thread.new { 40.times.sum { sleep 0.002; storage.compact } }
    reads = 1500.times.map { storage.get(format("%03d", rand(200))) }
    writer.join
    expect(merges.value).to be > 0
    expect(reads.uniq - %w[old new]).to be_empty
    expect(storage.each.to_a).to eq(200.times.map { |i| [ format("%03d", i), "new" ] })
  end

  it "keeps a removal until no older table has the key" do
    storage = open_storage
    storage.put("b", "y")
    storage.put("a", "x" * 50_000) # a big table, too big to be merged with small ones
    storage.delete("b")
    storage.flush_now
    2.upto(4) { |i| storage.put("a#{i}", "1") && storage.flush_now }
    expect(storage.compact).to eq(4)
    expect(storage.stats["tables"].size).to eq(2)
    expect(storage.get("b")).to be_nil
    expect(storage.each.map { |key, _| key }).not_to include("b")
  end

  it "loses only the record that a crash cut in half" do
    storage = open_storage
    storage.put("a", "1")
    storage.put("b", "2")
    storage.close
    log = Dir["#{@dir}/*.log"].first
    File.truncate(log, File.size(log) - 1)

    storage = open_storage
    expect([ storage.get("a"), storage.get("b") ]).to eq([ "1", nil ])
    storage.put("c", "3") # must come after the cut, not after the garbage
    storage = reopen(storage)
    expect([ storage.get("a"), storage.get("b"), storage.get("c") ]).to eq([ "1", nil, "3" ])
  end

  it "ignores the leftovers of a flush that never finished" do
    storage = open_storage
    storage.put("a", "1")
    storage.close
    File.write("#{@dir}/000009.table.tmp", "half")
    File.write("#{@dir}/000009.table", "not in the manifest")
    expect(open_storage.get("a")).to eq("1")
    expect(Dir["#{@dir}/000009*"]).to be_empty
  end

  it "notices a damaged block instead of returning garbage" do
    storage = open_storage
    storage.put("a", "hello")
    storage.flush_now
    storage.close
    table = Dir["#{@dir}/*.table"].first
    bytes = File.binread(table)
    bytes.setbyte(10, bytes.getbyte(10) ^ 1)
    File.binwrite(table, bytes)
    expect { open_storage.get("a") }.to raise_error(KvStore::SSTable::Corrupt)
  end

  it "refuses a second process on the same files" do
    storage = open_storage
    expect { open_storage }.to raise_error(/in use/)
    storage.close
  end

  it "lets many writers share one fsync" do
    storage = open_storage(memtable_bytes: 10_000_000)
    calls = 0
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original { |original| calls += 1; sleep 0.005; original.call }
    threads = 20.times.map { |i| Thread.new { 10.times { |j| storage.sync(storage.put("#{i}-#{j}", "x")) } } }
    threads.each(&:join)
    expect(calls).to be_between(10, 60) # 200 writes
  end

  it "never confirms a write after fsync has failed" do
    storage = open_storage
    ticket = storage.put("a", "1")
    allow_any_instance_of(File).to receive(:fsync).and_raise(Errno::EIO)
    expect { storage.sync(ticket) }.to raise_error(Errno::EIO)
    RSpec::Mocks.space.proxy_for(File) # the disk seems fine again
    expect { storage.sync(ticket) }.to raise_error(IOError)
  end

  it "has a bloom filter that is never wrong about a key it has" do
    keys = 1000.times.map { |i| "key#{i}" }
    filter = KvStore::BloomFilter.for(keys)
    expect(keys).to all(satisfy { |key| filter.maybe?(key) })
    expect(1000.times.count { |i| filter.maybe?("other#{i}") }).to be < 40
  end
end
