require "rails_helper"

RSpec.describe Reconcile do
  let(:start) { ClickHelpers::START }
  let(:range) { { from_ms: start - 3_600_000, to_ms: start + 3_600_000 } }

  before { at(start + 5000) }

  def run_all
    drain(aggregators)
    drain(archivers)
  end

  it "agrees with the stream when nothing went wrong" do
    ingest(Array.new(200) { click(at: start + rand(120_000), country: %w[ID SG][rand(2)]) })
    run_all
    result = described_class.call(**range)
    expect(result.differences).to eq(0)
  end

  it "finds a retry that came after the stream forgot the click id, and fixes it" do
    retried = click
    ingest(retried, Array.new(20) { click })
    run_all
    Pipeline.settings.dedup_seconds = 1
    Pipeline.redis.call("DEL", Pipeline.seen(Pipeline.partition_for(retried["click_id"]), retried["click_id"])) # it expired
    expect(ingest(retried)).to eq([ "accepted" ])
    run_all
    expect(total).to eq(22)

    result = described_class.call(**range, fix: true)
    expect([ result.differences, result.clicks_moved ]).to eq([ 1, 1 ])
    expect(total).to eq(21)
    expect(described_class.call(**range).differences).to eq(0)
  ensure
    Pipeline.settings.dedup_seconds = 86_400
  end

  it "only counts what the stream has counted, when the archive is ahead" do
    ingest(Array.new(50) { click })
    run_all
    ingest(Array.new(30) { click })
    drain(archivers) # archived, not counted yet
    expect(described_class.call(**range).differences).to eq(0)
  end

  # An aggregator commits between reading the counts and reading the positions.
  def commit_during_snapshot
    allow(Checkpoint).to receive(:positions).and_wrap_original do |original, consumer|
      race(1) { drain(aggregators("b")) } if consumer == "aggregator"
      original.call(consumer)
    end
  end

  it "takes the counts and the positions at the same moment" do
    ingest(Array.new(50) { click })
    run_all
    ingest(Array.new(30) { click })
    drain(archivers)
    Checkpoint.where(consumer: "aggregator").update_all(lease_until: 1.second.ago)
    commit_during_snapshot
    expect(described_class.call(**range).differences).to eq(0)
  end

  it "adds the correction, so that clicks counted meanwhile stay" do
    ingest(Array.new(50) { click }) # all in one row
    run_all
    AdClick.update_all("clicks = clicks + 7") # a bug
    allow_any_instance_of(described_class).to receive(:compare).and_wrap_original do |original, *args|
      ingest(Array.new(20) { click })
      drain(aggregators) # the stream goes on before the fix is written
      original.call(*args)
    end
    expect(described_class.call(**range, fix: true).clicks_moved).to eq(7)
    expect(total).to eq(70)
  end

  it "finds and fixes a bug in the stream, while the stream goes on" do
    ingest(Array.new(100) { click })
    run_all
    AdClick.update_all("clicks = clicks + 7") # a bug
    rows = AdClick.count

    ingest(Array.new(40) { click }) # comes in during the reconciliation
    results = race(2) { |i| i.zero? ? described_class.call(**range, fix: true) : drain(aggregators("b").each { |c| c.claim }) }
    expect(results.grep(Exception)).to be_empty
    Checkpoint.update_all(lease_until: 1.second.ago)
    run_all
    expect(results.first.clicks_moved).to eq(7 * rows)
    expect(total).to eq(140)
  end

  it "doesn't count lines that a crashed archiver wrote twice" do
    ingest(Array.new(30) { click })
    drain(aggregators)
    first = archivers("a")
    allow_any_instance_of(Archiver).to receive(:advance!).and_raise(PG::ConnectionBad) # wrote the file, then died
    first.each { |consumer| consumer.step(block_ms: nil) rescue PG::ConnectionBad }
    RSpec::Mocks.space.reset_all
    Checkpoint.where(consumer: "archiver").update_all(lease_until: 1.second.ago)
    drain(archivers("b"))
    lines = Dir.glob(File.join(Pipeline.settings.archive_dir, "**/*.ndjson")).sum { |file| File.readlines(file).size }
    expect(lines).to eq(60)
    expect(described_class.call(**range).differences).to eq(0)
  end

  it "skips half a line, and the click that was written again after it" do
    ingest(Array.new(5) { click })
    run_all
    file = Dir.glob(File.join(Pipeline.settings.archive_dir, "**/*.ndjson")).first
    copy = File.readlines(file).last.chomp
    File.open(file, "a") { |f| f.write(copy[0, 20]) } # a crash in the middle of a line
    Archive.append(file, [ copy ]) # after the restart, the same click again
    expect(File.readlines(file).last(2)).to eq([ "#{copy[0, 20]}\n", "#{copy}\n" ])
    expect(described_class.call(**range).differences).to eq(0)
  end

  it "waits for the archive" do
    ingest(Array.new(5) { click })
    drain(aggregators)
    expect { described_class.call(**range) }.to raise_error(Reconcile::ArchiveBehind)
  end

  it "runs once at a time" do
    ActiveRecord::Base.connection_pool.with_connection do |other|
      other.execute("SELECT pg_advisory_lock(#{Reconcile::LOCK})")
      expect { race(1) { described_class.call(**range) }.first.then { |e| raise e if e.is_a?(Exception) } }.to raise_error(Reconcile::Busy)
      other.execute("SELECT pg_advisory_unlock(#{Reconcile::LOCK})")
    end
  end
end
