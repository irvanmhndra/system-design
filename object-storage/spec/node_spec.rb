require_relative "spec_helper"

RSpec.describe Storage::Node do
  def open(size: 2000) = @node = described_class.new("n", File.join(@dir, "n"), volume_size: size)
  def reopen
    @node.close
    open
  end
  def files = Dir[File.join(@dir, "n", "*.vol")].sort
  def id(number) = [ number ].pack("N") * 4
  def data(number) = "shard #{number} ".b * 20

  it "keeps shards over a restart, in many volumes" do
    node = open
    40.times { node.put(id(it), data(it)) }
    expect(files.size).to be > 3
    node = reopen
    40.times { expect(node.get(id(it))).to eq(data(it)) }
  end

  it "saves once what is sent twice" do
    node = open
    2.times { node.put(id(1), data(1)) }
    expect(node.stats).to include(shards: 1, disk: data(1).bytesize + 31)
  end

  it "forgets what is deleted, also after a restart and when the put comes later" do
    node = open
    node.put(id(1), data(1))
    node.delete([ id(1), id(2) ])
    node = reopen
    expect { node.get(id(1)) }.to raise_error(Storage::NotFound)
    expect { node.put(id(2), data(2)) }.to raise_error(Storage::Invalid)
  end

  it "cuts off half a record at the end, wherever the power went away" do
    node = open(size: 1_000_000)
    3.times { node.put(id(it), data(it)) }
    whole = File.binread(files[0])
    record = data(0).bytesize + 31
    [ 1, 30, 31, 100, record - 1 ].each do |rest|
      @node.close
      File.binwrite(files[0], whole.byteslice(0, record * 2 + rest))
      node = open
      expect(node.stats).to include(shards: 2, disk: record * 2)
      expect(File.size(files[0])).to eq(record * 2)
      node.put(id(9), data(9))
      node = reopen
      expect(node.get(id(9))).to eq(data(9))
    end
  end

  it "notices a flipped bit" do
    node = open
    3.times { node.put(id(it), data(it)) }
    File.open(files[0], "r+b") { |file| file.pwrite("X", 31 + 5) }
    expect { node.get(id(0)) }.to raise_error(Storage::Corrupt)
    expect(node.check([ id(0), id(1), id(2), id(7) ])).to eq([ id(1), id(2) ])
  end

  it "starts with a broken header in an old volume, and has the rest" do
    node = open
    40.times { node.put(id(it), data(it)) }
    @node.close
    File.open(files[0], "r+b") { |file| file.pwrite("XXXX", 5) }
    expect { node = open }.to output(/can't be read/).to_stderr
    expect(node.get(id(39))).to eq(data(39))
  end

  it "gives space back and loses nothing" do
    node = open
    60.times { node.put(id(it), data(it)) }
    before = node.stats[:disk]
    node.delete((0...60).reject { it % 5 == 0 }.map { id(it) })
    expect(node.compact).to be > 0
    2.times do
      expect(node.stats[:disk]).to be < before / 2
      60.times { |n| n % 5 == 0 ? expect(node.get(id(n))).to(eq(data(n))) : expect { node.get(id(n)) }.to(raise_error(Storage::NotFound)) }
      node = reopen
    end
  end

  it "never brings back what was deleted, whatever is compacted when" do
    20.times do |round|
      random = Random.new(round)
      FileUtils.rm_rf(File.join(@dir, "n"))
      node = open(size: 1200)
      alive, count = {}, 0
      150.times do
        case random.rand(10)
        when 0..5 then node.put(id(count += 1), alive[count] = data(count))
        when 6..7 then alive.keys.sample(random:)&.then { |n| node.delete([ id(n) ]); alive.delete(n) }
        when 8 then node.compact(garbage: random.rand)
        else node = reopen
        end
      end
      node = reopen
      expect(node.stats[:shards]).to eq(alive.size)
      alive.each { |n, bytes| expect(node.get(id(n))).to eq(bytes) }
      node.close
    end
  end

  it "doesn't keep tombstones forever" do
    node = open
    30.times { node.put(id(it), data(it)) }
    node.delete((0...30).map { id(it) })
    30.times { |n| node.put(id(100 + n), data(n)) }
    3.times { node.compact(garbage: 0.1) }
    expect(node.instance_variable_get(:@dead).size).to be < 10
  end
end
