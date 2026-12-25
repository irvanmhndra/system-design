require_relative "spec_helper"

RSpec.describe Leaderboard::Service do
  before { service.tick }

  def points(board, player) = service.ranks.rank(service.board(board), player)&.fetch(:points)
  def in_redis = %w[all week day].to_h { |name| [ name, service.ranks.top(service.board(name), 100) ] }

  it "adds up on all three boards, and starts the day at zero" do
    service.record("m1", "ann", 10)
    clock.now += 86_400
    service.record("m2", "ann", 5)
    expect(%w[all week day].map { points(_1, "ann") }).to eq([ 15, 15, 5 ])
    clock.now += 7 * 86_400
    expect(%w[all week day].map { points(_1, "ann") }).to eq([ 15, nil, nil ])
  end

  it "counts a result once, however often it is sent" do
    answers = Array.new(3) { service.record("m1", "ann", 10) }
    expect(answers.map { _1[:added] }).to eq([ true, false, false ])
    expect(points("all", "ann")).to eq(10)
  end

  it "counts it once when it is sent at the same moment" do
    Array.new(8) { Thread.new { service.record("m1", "ann", 10) } }.each(&:join)
    expect(points("all", "ann")).to eq(10)
  end

  it "loses nothing when many matches of one player end together" do
    Array.new(8) { |n| Thread.new { 10.times { |m| service.record("m#{n}-#{m}", "ann", 1) } } }.each(&:join)
    expect(points("all", "ann")).to eq(80)
  end

  it "puts whoever was there first in front" do
    service.record("m1", "zoe", 10)
    clock.now += 1
    service.record("m2", "ann", 10)
    expect(names(in_redis["all"])).to eq(%w[zoe ann])
  end

  it "repairs Redis when we die right after saving" do
    allow(ranks).to receive(:put).and_raise(Leaderboard::Unavailable, "died")
    expect { service.record("m1", "ann", 10) }.to output(/not ranked yet/).to_stderr
    allow(ranks).to receive(:put).and_call_original
    expect(points("all", "ann")).to be_nil
    clock.now += 5
    service.tick
    expect(points("all", "ann")).to eq(10)
  end

  it "repairs it also when the same result is sent again" do
    allow(ranks).to receive(:put).and_raise(Leaderboard::Unavailable, "died")
    expect { service.record("m1", "ann", 10) }.to output.to_stderr
    allow(ranks).to receive(:put).and_call_original
    service.record("m1", "ann", 10)
    expect(points("all", "ann")).to eq(10)
  end

  it "says that it doesn't know, instead of showing an empty board, and builds it again" do
    50.times { |n| service.record("m#{n}", "p#{n % 20}", rand(1..100)) }
    before = in_redis
    lose_redis
    expect { service.ranks.top("all", 10) }.to raise_error(Leaderboard::Unavailable)
    service.record("late", "p1", 1) rescue nil
    service.tick
    after = in_redis
    expect(after["all"].sum { _1[:points] }).to eq(before["all"].sum { _1[:points] } + 1)
    expect(redis.call("KEYS", "lbtest:*").map { _1.split(":")[1] }.uniq.size).to eq(2) # one generation, and its name
  end

  it "doesn't lose a result that comes in during a rebuild" do
    20.times { |n| service.record("m#{n}", "p#{n}", 10) }
    lose_redis
    allow(store).to receive(:each_total).and_wrap_original do |original, *args, **options, &block|
      service.record("before", "p1", 5) # not read yet, but committed
      original.call(*args, **options, &block)
      service.record("after", "p2", 5) # read already
    end
    service.rebuild
    expect([ points("all", "p1"), points("all", "p2"), points("all", "p3") ]).to eq([ 15, 15, 10 ])
  end

  it "begins again when Redis is lost in the middle of a rebuild" do
    30.times { |n| service.record("m#{n}", "p#{n}", 10) }
    lose_redis
    lost = false
    allow(store).to receive(:each_total).and_wrap_original do |original, *args, **options, &block|
      original.call(*args, size: 10, **options) do |rows|
        if !lost && rows.any? { _1[1] == "p20" }
          lost = true
          lose_redis
        end
        block.call(rows)
      end
    end
    expect { service.tick }.to output(/tick/).to_stderr
    expect(ranks).not_to be_ready
    service.tick
    expect(ranks.size("all")).to eq(30)
  end

  it "keeps the old board while a new one is being built" do
    service.record("m1", "ann", 10)
    ranks.rebuild do |put|
      expect(points("all", "ann")).to eq(10)
      store.each_total([ "all" ]) { |rows| put.(rows) }
    end
    expect(points("all", "ann")).to eq(10)
  end

  it "lets only one rebuild" do
    lose_redis
    others = 0
    allow(store).to receive(:each_total).and_wrap_original do |original, *args, **options, &block|
      others += 1
      Leaderboard::Service.new(Leaderboard::Store.new(DATABASE), ranks, clock:).rebuild
      original.call(*args, **options, &block)
    end
    service.rebuild
    expect(others).to eq(1)
  end

  it "doesn't rebuild what is there, and cleans up after itself when it does" do
    expect(store).not_to receive(:each_total)
    service.rebuild
    service.record("m1", "ann", 10)
    2.times { ranks.rebuild { |put| put.([ [ "all", "ann", 1 ] ]) } }
    expect(redis.call("KEYS", "lbtest:*").size).to eq(2) # the generation and its one part
  end

  it "refuses nonsense" do
    [ [ "m", "ann", 0 ], [ "m", "ann", 10_001 ], [ "m", "ann", 1.5 ], [ "m", "", 1 ], [ "m", nil, 1 ], [ "m", "a b", 1 ] ].each do |it|
      expect { service.record(*it) }.to raise_error(Leaderboard::Invalid)
    end
  end

  it "refuses more points than fit, and saves nothing" do
    PG.connect(DATABASE).tap { |db| db.exec("INSERT INTO totals VALUES ('all', 'ann', #{Leaderboard::Value::MOST}, now())") }.close
    expect { service.record("m1", "ann", 1) }.to raise_error(Leaderboard::Invalid)
    expect(PG.connect(DATABASE).exec("SELECT count(*) FROM results").getvalue(0, 0)).to eq("0")
  end
end

RSpec.describe Leaderboard::Api do
  let(:api) { Rack::MockRequest.new(Rack::Lint.new(described_class.new(service))) }

  before { service.tick }

  def post(match, body) = api.post("/v1/matches/#{match}/results", input: body.is_a?(String) ? body : JSON.generate(body))
  def get(path) = api.get("/v1/boards/#{path}").then { |it| [ it.status, JSON.parse(it.body) ] }

  it "goes from results to ranks" do
    post("m1", player: "ann", points: 10)
    post("m1", player: "bob", points: 20)
    post("m2", player: "cid", points: 15)
    expect(get("day/top?count=2")).to eq([ 200, { "players" => [ { "rank" => 1, "player" => "bob", "points" => 20 }, { "rank" => 2, "player" => "cid", "points" => 15 } ], "total" => 3 } ])
    expect(get("all/players/cid?around=1")[1]["players"].map { _1["player"] }).to eq(%w[bob cid ann])
    expect(get("all/players?ids=ann,cid,zoe")[1]["players"].map { _1["rank"] }).to eq([ 1, 2 ])
  end

  it "refuses nonsense" do
    expect([ post("m", "{"), post("m", "[]"), post("m", player: "ann", points: "9") ].map(&:status)).to eq([ 422 ] * 3)
    expect([ "year/top", "all/top?count=0", "all/top?count=x", "all/players", "all/players/ann?around=51" ].map { get(_1)[0] }).to eq([ 422 ] * 5)
    expect(get("all/players/ann")[0]).to eq(404)
  end

  it "answers 503 when Redis is empty" do
    lose_redis
    expect { expect(get("all/top")[0]).to eq(503) }.to output.to_stderr
  end
end
