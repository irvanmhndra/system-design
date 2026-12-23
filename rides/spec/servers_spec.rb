require "timeout"

# The processes over TCP: one ride from start to charge, workers waiting for work, a
# worker killed in the middle, and stopping cleanly.
RSpec.describe "The servers" do
  def ask(port, request) = Rides::Connection.new("127.0.0.1", port, timeout: 2).then { |connection| connection.call(request).tap { connection.close } }

  def wait_until(seconds = 10)
    Timeout.timeout(seconds) { sleep 0.05 until yield }
  end

  before do
    @shards = Rides::SHARDS.to_h { |name| [ name, Rides::ShardServer.new(name, File.join(@dir, name), port: 0, sync: false) ] }
    @engine = Rides::EngineServer.new(File.join(@dir, "engine"), port: 0, sync: false)
    @wallet = Rides::WalletServer.new(File.join(@dir, "wallet"), port: 0, sync: false)
    @addresses = @shards.transform_values { |server| [ "127.0.0.1", server.port ] }
  end

  after do
    @workers&.each(&:close)
    [ *@shards.values, @engine, @wallet ].each(&:close)
  end

  def worker(name, on_exit: -> { Thread.current.kill }) = Rides::Worker.new(name, engine: [ "127.0.0.1", @engine.port ], shards: @addresses, wallet: [ "127.0.0.1", @wallet.port ], on_exit:)
  def phone(driver, lat, lng, state = "free")
    ask(@addresses[Rides::Map.shard(lat, lng)][1], { "api" => "ping", "driver" => driver, "lat" => lat, "lng" => lng, "state" => state })
    ask(@addresses[Rides::Map.home(driver)][1], { "api" => "poll", "driver" => driver, "state" => state })
  end
  def flow(id) = ask(@engine.port, { "api" => "describe", "id" => id })

  it "takes one ride from start to charge" do
    @workers = [ worker("a") ]
    phone("bandung-1", -6.917, 107.61)
    from, to = [ -6.918, 107.611 ], [ -6.95, 107.65 ]
    ask(@engine.port, { "api" => "start", "id" => "t1", "type" => "trip", "input" => { "from" => from, "to" => to, "rider" => "r1" } })
    wait_until { phone("bandung-1", -6.917, 107.61)["offer"] == "t1" }
    ask(@engine.port, { "api" => "signal", "id" => "t1", "name" => "answer:bandung-1", "data" => { "accept" => true } })
    wait_until { phone("bandung-1", -6.917, 107.61)["assigned"] == "t1" }
    ask(@engine.port, { "api" => "signal", "id" => "t1", "name" => "dropped:bandung-1", "data" => {} })
    wait_until { flow("t1")["closed"] }
    expect(flow("t1")["result"]).to eq({ "status" => "completed", "driver" => "bandung-1", "fare" => Rides.fare(from, to), "tried" => 1 })
    expect(ask(@wallet.port, { "api" => "ledger" }).slice("count", "total")).to eq({ "count" => 1, "total" => Rides.fare(from, to) })
    expect(phone("bandung-1", -6.917, 107.61)).to eq({ "offer" => nil, "assigned" => nil })
  end

  it "gives a waiting worker its work as soon as there is some" do
    asked = Thread.new do
      started = Rides.now
      [ ask(@engine.port, { "api" => "take_decision", "worker" => "w1" })["id"], Rides.now - started ]
    end
    sleep 0.3
    ask(@engine.port, { "api" => "start", "id" => "t1", "type" => "trip", "input" => { "from" => [ -6.9, 107.6 ], "to" => [ -6.9, 107.6 ], "rider" => "r" } })
    id, took = asked.value
    expect(id).to eq("t1")
    expect(took).to be_between(0.3, 0.6)
    expect(ask(@engine.port, { "api" => "take_decision", "worker" => "w1" })).to eq({}) # after a second of nothing
  end

  it "carries on with another worker when one is killed" do
    exited = Queue.new
    @workers = [ worker("a", on_exit: -> { exited << true && Thread.current.kill }) ]
    ask(@engine.port, { "api" => "start", "id" => "t1", "type" => "trip", "input" => { "from" => [ -6.9, 107.6 ], "to" => [ -6.9, 107.6 ], "rider" => "r" } })
    wait_until { flow("t1")["events"] > 3 }
    ask(@engine.port, { "api" => "kill_worker", "worker" => "a" })
    Timeout.timeout(3) { exited.pop }
    events = flow("t1")["events"]
    @workers << worker("b")
    wait_until { flow("t1")["events"] > events + 2 } # nobody near: it keeps looking, on b
  end

  %w[shard wallet engine].each do |kind|
    it "stops bin/#{kind} on TERM" do
      args = { "shard" => [ "bandung", "0" ], "wallet" => [ "0" ], "engine" => [ "0" ] }.fetch(kind)
      pid = Process.spawn("bin/#{kind}", *args, File.join(@dir, "own-#{kind}"), chdir: File.expand_path("..", __dir__), %i[out err] => File::NULL)
      sleep 1.5
      Process.kill("TERM", pid)
      expect(Timeout.timeout(3) { Process.wait2(pid).last.success? }).to be(true)
    rescue Timeout::Error
      Process.kill("KILL", pid)
      Process.wait(pid)
      raise "bin/#{kind} kept running after TERM"
    end
  end
end
