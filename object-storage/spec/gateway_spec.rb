require_relative "spec_helper"

RSpec.describe Storage::Gateway do
  it "gives back what it got, in any size" do
    [ 0, 1, 999, 1000, 1001, 3500 ].each do |size|
      bytes = SecureRandom.bytes(size)
      expect(put("a/#{size}", bytes)).to eq(Digest::MD5.hexdigest(bytes))
      expect(get("a/#{size}")).to eq(bytes)
    end
  end

  it "reads parts of an object" do
    bytes = SecureRandom.bytes(3500)
    put("a", bytes)
    [ 0..0, 0..999, 999..1000, 1500..3200, 3499..3499 ].each { expect(get("a", range: it)).to eq(bytes[it]) }
  end

  it "reads with any two nodes off, and not with three" do
    bytes = SecureRandom.bytes(500)
    put("a", bytes)
    holders = catalog.stripes(gateway.head("photos", "a").blobs)[0].nodes
    holders.combination(2) do |pair|
      pair.each { nodes[it].off = true }
      expect(get("a")).to eq(bytes)
      pair.each { nodes[it].off = false }
    end
    holders.first(3).each { nodes[it].off = true }
    expect { get("a") }.to raise_error(Storage::Unavailable)
  end

  it "reads around a broken shard" do
    bytes = SecureRandom.bytes(900)
    put("a", bytes)
    stripe = catalog.stripes(gateway.head("photos", "a").blobs)[0]
    path = Dir[File.join(@dir, stripe.nodes[0], "*.vol")][0]
    File.open(path, "r+b") { |file| file.pwrite("\xff\x00\xff\x00".b, 50) }
    expect(get("a")).to eq(bytes)
  end

  it "shows the old object until the new one is complete, also when that fails" do
    put("a", "old" * 500)
    nodes.values.first(4).each { it.off = true }
    expect { put("a", "new" * 500) }.to raise_error(Storage::Unavailable)
    nodes.each_value { it.off = false }
    expect(get("a")).to eq("old" * 500)
    keeper.take_out_trash
    expect(shard_count).to eq(12) # 2 stripes of the old one
  end

  it "says saved with 5 shards, and not with 4" do
    allow(shards).to receive(:choose).and_return(%w[n1 n2 n3 n4 n5 n6])
    nodes["n1"].off = true
    put("a", "x")
    nodes["n2"].off = true
    expect { put("a", "y") }.to raise_error(Storage::Unavailable, /4 of 6/)
    expect(get("a")).to eq("x")
  end

  it "takes the last one of many writers, and leaves only its shards" do
    Array.new(8) { |n| Thread.new { put("a", n.to_s * 1500) } }.each(&:join)
    expect(get("a")).to match(/\A(\d)\1{1499}\z/)
    keeper.take_out_trash
    expect(shard_count).to eq(12)
  end

  it "deletes, and the bytes go later" do
    put("a", "x" * 1500)
    gateway.delete("photos", "a")
    expect { get("a") }.to raise_error(Storage::NotFound)
    expect(shard_count).to eq(12)
    expect(keeper.take_out_trash).to eq(1)
    expect(shard_count).to eq(0)
    expect(db.exec("SELECT count(*) FROM stripes").getvalue(0, 0)).to eq("0")
  end

  it "lets a download finish that began before the delete" do
    bytes = SecureRandom.bytes(3000)
    put("a", bytes)
    download = gateway.enum_for(:read, gateway.head("photos", "a"))
    first = download.next
    gateway.delete("photos", "a")
    Storage::Keeper.new(catalog, shards, trash: 60).take_out_trash
    expect(first + download.next + download.next).to eq(bytes)
  end

  describe "in parts" do
    let(:parts) { [ "a" * 1500, "b" * 200, "c" * 1100 ] }

    it "makes one object of them, in any order of arrival" do
      upload = gateway.start_upload("photos", "big")
      etags = [ 3, 1, 2 ].to_h { [ it, gateway.put_part(upload, it, StringIO.new(parts[it - 1])) ] }
      expect { get("big") }.to raise_error(Storage::NotFound)
      expect(gateway.complete(upload, etags.sort)).to end_with("-3")
      expect(get("big")).to eq(parts.join)
      expect(get("big", range: 1400..1750)).to eq(parts.join[1400..1750])
    end

    it "takes the newer of two parts with one number, and throws away what isn't used" do
      upload = gateway.start_upload("photos", "big")
      gateway.put_part(upload, 1, StringIO.new("old"))
      etag = gateway.put_part(upload, 1, StringIO.new("new"))
      gateway.put_part(upload, 2, StringIO.new("not wanted"))
      gateway.complete(upload, [ [ 1, etag ] ])
      expect(get("big")).to eq("new")
      keeper.take_out_trash
      expect(shard_count).to eq(6)
    end

    it "refuses parts that aren't here, another one, or in disorder, and can still go on" do
      upload = gateway.start_upload("photos", "big")
      one, two = gateway.put_part(upload, 1, StringIO.new("1")), gateway.put_part(upload, 2, StringIO.new("2"))
      [ [], [ [ 1, one ], [ 3, two ] ], [ [ 1, two ] ], [ [ 2, two ], [ 1, one ] ], [ [ 1, one ], [ 1, one ] ] ].each do |wanted|
        expect { gateway.complete(upload, wanted) }.to raise_error(Storage::Invalid)
      end
      gateway.complete(upload, [ [ 1, one ], [ 2, two ] ])
      expect(get("big")).to eq("12")
      expect { gateway.put_part(upload, 3, StringIO.new("late")) }.to raise_error(Storage::NotFound)
    end

    it "leaves nothing when it is aborted, or forgotten for a week" do
      gone, forgotten = Array.new(2) { gateway.start_upload("photos", "big").tap { |it| gateway.put_part(it, 1, StringIO.new("x")) } }
      gateway.abort(gone)
      db.exec_params("UPDATE uploads SET created_at = now() - interval '8 days' WHERE id = $1", [ forgotten ])
      keeper.take_out_trash
      expect(shard_count).to eq(0)
    end
  end

  describe "listing" do
    before { %w[a.txt b/1 b/2 b/c/3 b0 d/4 é/5 z].each { put(it, "x") } }

    def list(**) = gateway.list("photos", **).then { |it| [ it[:objects].map { |o| o[:key] }, it[:folders] ] }

    it "shows folders that aren't there" do
      expect(list(delimiter: "/")).to eq([ %w[a.txt b0 z], %w[b/ d/ é/] ])
      expect(list(prefix: "b/", delimiter: "/")).to eq([ %w[b/1 b/2], %w[b/c/] ])
      expect(list(prefix: "b")).to eq([ %w[b/1 b/2 b/c/3 b0], [] ])
      expect(list(prefix: "b", delimiter: "/")).to eq([ %w[b0], %w[b/] ])
      expect(list(prefix: "nothing")).to eq([ [], [] ])
    end

    it "gives the same page by page" do
      [ nil, "/" ].each do |delimiter|
        (1..4).each do |limit|
          pages, after = [], ""
          while after
            page = gateway.list("photos", delimiter:, limit:, after:)
            pages += page[:objects].map { it[:key] } + page[:folders]
            after = page[:after]
          end
          expect(pages.sort).to eq(list(delimiter:).flatten.sort)
        end
      end
    end
  end
end

RSpec.describe Storage::Keeper do
  def stripes = catalog.stripes(gateway.head("photos", "a").blobs)

  it "makes the shards of a dead node again, elsewhere" do
    bytes = SecureRandom.bytes(5000)
    put("a", bytes)
    dead = stripes[0].nodes[0]
    nodes[dead].off = true
    expect(keeper.repair).to eq({}) # it only doesn't answer
    lost = stripes.count { it.nodes.include?(dead) }
    expect(keeper.repair(dead: [ dead ])).to eq(restored: lost)
    expect(stripes.flat_map(&:nodes)).not_to include(dead)
    expect(stripes.map { it.nodes.uniq.size }.uniq).to eq([ 6 ])
    stripes[0].nodes.sample(2).each { nodes[it].off = true }
    expect(get("a")).to eq(bytes)
  end

  it "repairs two lost shards of one stripe" do
    bytes = SecureRandom.bytes(800)
    put("a", bytes)
    dead = stripes[0].nodes.sample(2)
    expect(keeper.repair(dead:)).to eq(restored: 2)
    expect(get("a")).to eq(bytes)
  end

  it "finds flipped bits, also in shards nobody reads" do
    put("a", "x" * 900)
    stripe = stripes[0]
    File.open(Dir[File.join(@dir, stripe.nodes[5], "*.vol")][0], "r+b") { |file| file.pwrite("\xff".b, 60) }
    expect(keeper.repair).to eq(restored: 1)
    expect(keeper.repair).to eq({})
    expect(shard_count).to eq(6)
  end

  it "writes what a node missed while it was off" do
    off = nodes.values.first(1).each { it.off = true }
    8.times { put("a#{it}", "x" * 900) }
    off.each { it.off = false }
    missing = catalog.enum_for(:each_stripe).to_a.flatten.count { it.nodes.include?("n1") }
    expect(keeper.repair[:restored]).to eq(missing)
    expect(keeper.repair).to eq({})
  end

  it "leaves no shard behind when the object is deleted during the repair" do
    put("a", "x" * 900)
    dead = stripes[0].nodes[0]
    allow(catalog).to receive(:move_shard).and_wrap_original do |original, *arguments|
      gateway.delete("photos", "a")
      original.call(*arguments)
    end
    expect(keeper.repair(dead: [ dead ])).to eq(gone: 1)
    keeper.take_out_trash
    expect(shard_count).to eq(0)
  end

  it "asks a node again that was off when the trash went out" do
    put("a", "x" * 900)
    off = nodes[stripes[0].nodes[0]]
    gateway.delete("photos", "a")
    off.off = true
    expect(keeper.take_out_trash).to eq(0)
    off.off = false
    expect(keeper.take_out_trash).to eq(1)
    expect(shard_count).to eq(0)
  end

  it "takes out everything, also behind trash that has to wait" do
    stub_const("Storage::Catalog::PORTION", 2)
    8.times { put("a#{it}", "x" * 900) }
    nodes["n1"].off = true
    waiting = catalog.enum_for(:each_stripe).to_a.flatten.count { it.nodes.include?("n1") }
    8.times { gateway.delete("photos", "a#{it}") }
    expect(keeper.take_out_trash).to eq(8 - waiting)
    nodes["n1"].off = false
    expect(keeper.take_out_trash).to eq(waiting)
    expect(shard_count).to eq(0)
  end

  it "cleans up after a gateway that died while writing, and stops one that wasn't dead" do
    blob = catalog.start_blob
    ids, names = shards.new_ids, shards.choose
    catalog.add_stripe(blob, 0, 3, ids, names)
    shards.write("abc", ids, names)
    db.exec("UPDATE blobs SET changed_at = now() - interval '2 days'")
    keeper.take_out_trash
    expect(shard_count).to eq(0)
    slow = catalog.start_blob
    db.exec("UPDATE blobs SET state = 'trash'")
    expect { catalog.publish("photos", "a", slow, 3, "e", "t") }.to raise_error(Storage::Unavailable)
    expect(catalog.find("photos", "a")).to be_nil
  end
end
