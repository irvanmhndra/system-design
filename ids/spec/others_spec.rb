require_relative "spec_helper"

RSpec.describe Ids::Blocks do
  before { registry }

  it "counts without gaps, and asks the database once for each block" do
    blocks = described_class.new(db, "orders", size: 10)
    expect(Array.new(25) { blocks.next_id }).to eq((1..25).to_a)
    expect(db.exec("SELECT next FROM blocks").getvalue(0, 0)).to eq("31")
  end

  it "never gives the same to two servers" do
    ids = Array.new(4) { Thread.new { own = PG.connect(DATABASE); blocks = described_class.new(own, "orders", size: 7); Array.new(500) { blocks.next_id }.tap { own.close } } }.flat_map(&:value)
    expect(ids.uniq.size).to eq(2000)
  end

  it "loses the rest of the block with the server" do
    described_class.new(db, "orders", size: 10).next_id
    expect(described_class.new(db, "orders", size: 10).next_id).to eq(11)
  end
end

RSpec.describe Ids::Uuid7 do
  it "is a valid version 7" do
    expect(described_class.generate).to match(/\A\h{8}-\h{4}-7\h{3}-[89ab]\h{3}-\h{12}\z/)
  end

  it "begins with the time, so later ones sort after earlier ones" do
    expect(described_class.generate(1000)).to start_with("00000000-03e8-7")
    ids = (1..200).map { |time| described_class.generate(time * 1000) }
    expect(ids).to eq(ids.sort)
  end
end

RSpec.describe Ids::Api do
  let(:api) { Rack::MockRequest.new(Rack::Lint.new(described_class.new(Ids::Worker.new(registry(workers: 1))))) }

  it "gives ids as strings, because JavaScript would round them" do
    ids = JSON.parse(api.post("/v1/ids?count=3").body)["ids"]
    expect(ids).to all(match(/\A\d+\z/))
    expect(ids.uniq.size).to eq(3)
    expect(JSON.parse(api.post("/v1/ids").body)["ids"].size).to eq(1)
  end

  it "says what is in an id" do
    id = Ids::Layout.pack(Ids::Layout::EPOCH + 1, 7, 9)
    expect(JSON.parse(api.get("/v1/ids/#{id}").body)).to eq("time" => "2026-01-01T00:00:00.001Z", "worker" => 7, "sequence" => 9)
  end

  it "refuses nonsense" do
    %w[0 10001 -1 x 1.5].each { |count| expect(api.post("/v1/ids?count=#{count}").status).to eq(400) }
    expect(api.get("/v1/ids/#{2**63}").status).to eq(404)
    expect(api.get("/v1/ids/x").status).to eq(404)
    expect(api.get("/v1/ids").status).to eq(404)
  end

  it "says 503 when it has no number" do
    api.post("/v1/ids")
    other = Rack::MockRequest.new(described_class.new(Ids::Worker.new(registry(workers: 1))))
    expect(other.post("/v1/ids").status).to eq(503)
  end
end
