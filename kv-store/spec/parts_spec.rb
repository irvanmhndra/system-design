RSpec.describe "The parts" do
  describe KvStore::Record do
    def write(record, dot, value, context: {}) = record.write(dot:, context:, value:, deleted: false, at: 0)

    let(:empty) { described_class::EMPTY }

    it "keeps both when neither author knew about the other" do
      first = write(empty, [ "n1", 1 ], "a")
      both = write(first, [ "n1", 2 ], "b") # same node, still concurrent
      expect(both.values).to eq(%w[a b])
      expect(write(both, [ "n2", 1 ], "a+b", context: both.context).values).to eq([ "a+b" ])
    end

    it "replaces only what the author had seen" do
      first = write(empty, [ "n1", 1 ], "a")
      both = write(first, [ "n2", 1 ], "b")
      expect(write(both, [ "n3", 1 ], "a2", context: first.context).values).to contain_exactly("b", "a2")
    end

    it "comes to the same result in any order, and when merged twice" do
      100.times do
        # Five nodes write and copy at random, then all copies meet.
        copies = Array.new(5, empty)
        counter = 0
        20.times do
          i, j = rand(5), rand(5)
          if rand < 0.5
            seen = rand < 0.7 ? copies[i].context : {}
            copies[i] = write(copies[i], [ "n#{i}", counter += 1 ], counter, context: seen)
          else
            copies[i] = copies[i].merge(copies[j])
          end
        end
        expected = copies.reduce(:merge)
        shuffled = (copies + copies.sample(2)).shuffle.reduce { |a, b| rand < 0.5 ? a.merge(b) : b.merge(a) }
        expect(shuffled).to eq(expected)
        expect(shuffled.digest).to eq(expected.digest)
      end
    end

    it "survives being saved" do
      record = write(empty, [ "n1", 1 ], { "name" => "Bu Ída 🥚" })
      expect(described_class.load(record.dump.b).values).to eq([ { "name" => "Bu Ída 🥚" } ])
    end
  end

  describe KvStore::Ring do
    let(:five) { described_class.new(%w[n1 n2 n3 n4 n5]) }

    def shares(ring) = 256.times.flat_map { |partition| ring.owners(partition, 3) }.tally

    it "gives everyone a fair share" do
      expect(shares(five).values).to all(be_within(35).percent_of(256 * 3 / 5.0))
    end

    it "moves about 1 in 6 copies for a sixth node, and only to that node" do
      six = described_class.new(%w[n1 n2 n3 n4 n5 n6])
      moved = 256.times.sum do |partition|
        new = six.owners(partition, 3) - five.owners(partition, 3)
        expect(new - [ "n6" ]).to be_empty
        new.size
      end
      expect(moved / (256 * 3.0)).to be_within(0.06).of(1 / 6.0)
    end
  end

  describe KvStore::Identity do
    let(:path) { File.join(@dir, "identity.json") }

    it "never gives out the same dot twice, not even after a crash or a new disk" do
      dots = 3.times.flat_map { described_class.new(path, "n1").then { |identity| Array.new(3) { identity.next_dot } } }
      dots += Array.new(10_001) { nil }.then { |list| described_class.new(path, "n1").then { |identity| list.map { identity.next_dot } } }
      File.delete(path)
      dots << described_class.new(path, "n1").next_dot
      expect(dots.uniq.size).to eq(dots.size)
    end
  end

  describe KvStore::HashTree do
    it "depends on what is there, not on how it got there" do
      record = ->(number) { KvStore::Record::EMPTY.write(dot: [ "n1", number ], context: {}, value: 1, deleted: false, at: 0) }
      one, other = described_class.new, described_class.new
      one.change("a", nil, record[1])
      one.change("a", record[1], record[2])
      one.change("b", nil, record[3])
      one.change("b", record[3], nil)
      other.change("a", nil, record[2])
      partition = KvStore::Position.partition("a")
      expect(one.root(partition)).to eq(other.root(partition))
      expect(one.keys).to eq(1)
      other.change("a", record[2], record[1])
      expect(one.root(partition)).not_to eq(other.root(partition))
    end
  end
end
