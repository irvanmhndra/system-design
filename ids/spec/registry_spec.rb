require_relative "spec_helper"

RSpec.describe Ids::Registry do
  def expire(worker) = db.exec_params("UPDATE workers SET till = 1000 WHERE id = $1", [ worker ])

  it "gives everybody another number, and nobody one when all are taken" do
    registry = registry(workers: 3)
    expect(Array.new(4) { registry.acquire("a")&.worker }).to eq([ 0, 1, 2, nil ])
  end

  it "gives different numbers to servers that start together" do
    registries = Array.new(8) { registry(workers: 8) }
    workers = registries.map { |it| Thread.new { it.acquire("a")&.worker } }.map(&:value)
    expect(workers.compact.uniq.size).to eq(workers.compact.size)
    expect(workers.compact.size).to be >= 7 # one may find all free rows locked, and asks again
  end

  it "lets the next holder start where the last one had to stop" do
    registry = registry(workers: 1)
    registry.acquire("first")
    expire(0)
    second = registry.acquire("second")
    expect(second).to have_attributes(worker: 0, epoch: 2, after: 1000)
  end

  it "renews a lease that ran out if nobody took it, and not when somebody did" do
    registry = registry(workers: 1)
    lease = registry.acquire("first")
    expire(0)
    expect(registry.renew(lease).till).to be > 1000
    expire(0)
    registry.acquire("second")
    expect(registry.renew(lease)).to be_nil
  end

  it "frees a number at once when it is given back, but not the times it used" do
    registry = registry(workers: 1)
    lease = registry.acquire("first")
    registry.release(lease, 5000)
    expect(registry.acquire("second").after).to eq(5000)
  end

  it "doesn't let an old holder give back what is no longer theirs" do
    registry = registry(workers: 1)
    old = registry.acquire("first")
    expire(0)
    registry.acquire("second")
    registry.release(old, 5000)
    expect(registry.acquire("third")).to be_nil
  end

  it "keeps two holders of one number apart, even when the first is frozen and wakes up" do
    registry = registry(workers: 1, ttl: 300)
    first = Ids::Worker.new(registry)
    before = first.next_ids(10)
    sleep 0.35
    second = Ids::Worker.new(registry(workers: 1, ttl: 300))
    expect(second.number).to eq(first.number)
    expect { first.next_ids(1) }.to raise_error(Ids::OutsideLease)
    expect((before + second.next_ids(10)).uniq.size).to eq(20)
  end

  it "keeps them apart when the first one's clock is slow" do
    clock = Helpers::Clock.new(Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond))
    first = Ids::Worker.new(registry(workers: 1, ttl: 200), clock:)
    before = first.next_ids(10)
    sleep 0.25 # the first one's clock stands still
    second = Ids::Worker.new(registry(workers: 1, ttl: 200))
    expect((before + first.next_ids(10) + second.next_ids(10)).uniq.size).to eq(30)
  end
end

RSpec.describe Ids::Worker do
  it "takes another number when it lost its own" do
    worker = described_class.new(registry(workers: 2))
    expect(worker.number).to eq(0)
    db.exec("UPDATE workers SET epoch = 9, till = till + 60000 WHERE id = 0")
    worker.tick
    expect(worker.number).to eq(1)
    expect(Ids::Layout.unpack(worker.next_ids(1)[0])[:worker]).to eq(1)
  end

  it "says that it has nothing to give, and gets a number later" do
    first = described_class.new(registry(workers: 1))
    second = described_class.new(registry(workers: 1))
    expect { second.next_ids(1) }.to raise_error(Ids::Unavailable)
    first.next_ids(1)
    first.stop
    sleep 0.005
    second.tick
    expect(second.next_ids(1).size).to eq(1)
  end

  it "goes on without the database until the lease ends" do
    registry = registry(workers: 1, ttl: 200)
    worker = described_class.new(registry)
    allow(registry).to receive(:renew).and_raise(PG::ConnectionBad, "gone")
    expect { worker.tick }.to output(/doesn't answer/).to_stderr
    expect(worker.next_ids(1).size).to eq(1)
    sleep 0.25
    expect { worker.next_ids(1) }.to raise_error(Ids::OutsideLease)
  end

  it "connects again when the database is back, and keeps its number" do
    registry = registry(workers: 1, ttl: 200)
    worker = described_class.new(registry)
    db.exec("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()")
    sleep 0.25
    expect { worker.tick }.to output(/doesn't answer/).to_stderr
    worker.tick
    expect(worker.number).to eq(0)
    expect(worker.next_ids(1).size).to eq(1)
  end
end
