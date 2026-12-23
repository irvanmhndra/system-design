require "rails_helper"

RSpec.describe Aggregator do
  let(:start) { ClickHelpers::START }

  before { at(start + 5000) }

  def accepted(clicks) = ingest(clicks).count("accepted")

  describe "exactly once" do
    it "counts every click once, though a crash makes it read some twice" do
      sent = accepted(Array.new(300) { click(at: start + rand(60_000)) })
      first = aggregators("a")
      first.each { |consumer| consumer.step(block_ms: nil) }
      # A crash in the middle of a commit: nothing of that transaction stays.
      calls = 0
      allow(AdClick).to receive(:add).and_wrap_original { |add, rows| (calls += 1) == 1 ? raise(PG::ConnectionBad) : add.call(rows) }
      ingest(Array.new(100) { click })
      expect { first.each { |consumer| consumer.step(block_ms: nil) } }.to raise_error(PG::ConnectionBad)

      # Another worker starts from the last commit, after the lease has run out.
      Checkpoint.update_all(lease_until: 1.second.ago)
      drain(aggregators("b"))
      expect(total).to eq(sent + 100)
    end

    it "throws away the work of a worker that only seemed dead" do
      accepted(Array.new(50) { click })
      zombie = aggregators("zombie")
      Checkpoint.update_all(lease_until: 1.second.ago) # it froze, and the lease ran out
      drain(aggregators("new"))
      expect(total).to eq(50)

      ingest(Array.new(10) { click })
      zombie.each { |consumer| consumer.step(block_ms: nil) } # it wakes up and commits what it read
      expect(zombie.map(&:owned?)).to all(be(false))
      expect(total).to eq(50)
    end

    it "fences even when the zombie still has the old position" do
      accepted(Array.new(20) { click })
      zombie = aggregators("zombie")
      Checkpoint.update_all(lease_until: 1.second.ago)
      fresh = aggregators("new") # claimed, but hasn't committed anything yet
      zombie.each { |consumer| consumer.step(block_ms: nil) }
      drain(fresh)
      expect(total).to eq(20)
    end

    it "lets several partitions add to the same rows at once, without deadlocks" do
      accepted(Array.new(2000) { |i| click(ad_id: ad(1 + i % 3).id, country: %w[ID SG MY][i % 3], at: start + i % 4 * 1000) })
      results = race(8) { |p| Aggregator.new(p, owner: "a").tap(&:claim).then { |consumer| drain([ consumer ]) } }
      expect(results.grep(Exception)).to be_empty
      expect(total).to eq(2000)
    end
  end

  it "updates rows in one order, whatever order a batch has them in" do
    keys = Array.new(40) { |i| [ ad(1 + i % 2).id, start + i * 60_000, "ID" ] }
    results = race(8) do
      10.times { AdClick.add(keys.shuffle.to_h { |key| [ key, [ 1, 0 ] ] }) }
      :ok
    end
    expect(results.grep(Exception)).to be_empty # not ActiveRecord::Deadlocked
    expect(total).to eq(8 * 10 * 40)
  end

  describe "time" do
    it "marks clicks late only for windows that may have been seen as final" do
      ingest(click(at: start + 70_000)) # moves the watermark to start + 55 s: the first window is still open
      drain(aggregators)
      ingest(click(at: start + 10_000))
      drain(aggregators)
      expect(late).to eq(0)

      at(start + 200_000)
      drain(aggregators) # nothing new: the watermark follows the clock
      expect(Pipeline.final_until_ms).to eq(start + 185_000)
      ingest(click(at: start + 30_000), click(at: start + 190_000))
      drain(aggregators)
      expect([ total, late ]).to eq([ 4, 1 ])
    end

    it "doesn't call a click late because of a newer click in the same batch" do
      at(start + 100_000)
      ids = Array.new(200) { SecureRandom.uuid }.group_by { |id| Pipeline.partition_for(id) }.values.find { |list| list.size >= 2 }
      ingest(click(at: start + 90_000, id: ids[0]), click(at: start + 10_000, id: ids[1])) # one partition, one batch
      drain(aggregators)
      expect(late).to eq(0)
    end

    it "makes nothing final while one partition has nobody counting it" do
      at(start + 200_000)
      consumers = aggregators
      consumers.first.release
      drain(consumers)
      expect(Pipeline.final_until_ms).to eq(0)
    end

    it "keeps the watermark of a busy partition from running ahead of its clicks" do
      at(start + 600_000)
      ingest(click(at: start))
      consumers = aggregators
      consumers.each { |consumer| consumer.step(block_ms: nil) } # handles the click, not idle yet
      expect(Checkpoint.where(consumer: "aggregator").maximum(:watermark_ms)).to be <= start + 600_000 - 15_000
    end
  end

  it "forgets what both consumers have handled, and nothing else" do
    accepted(Array.new(200) { click })
    drain(aggregators)
    lengths = -> { Array.new(8) { |p| Pipeline.redis.call("XLEN", Pipeline.stream(p)) }.sum }
    expect(lengths.call).to eq(200) # the archiver hasn't seen them

    drain(archivers)
    at(start + 10_000) # trimming happens once a second
    drain(aggregators)
    expect(lengths.call).to be <= 8 # the last handled entry of each partition stays
  end
end
