# Three shard servers and a coordinator over TCP, in this process.

# Notes, in the thread that does it, what was written, synced and sent.
module Recording
  class << self
    attr_accessor :events
  end

  def self.note(name) = events&.push([ Thread.current, name ])
end
Transactions::Journal::Disk.prepend(Module.new do
  define_method(:append) { |record| Recording.note(record["t"]).then { super(record) } }
  define_method(:wait) { |*args| Recording.note(:wait).then { super(*args) } }
end)
Transactions::Wire.singleton_class.prepend(Module.new { define_method(:write) { |socket, head| Recording.note(:send).then { super(socket, head) } } })

RSpec.describe "Cluster" do
  def free_port = TCPServer.new("127.0.0.1", 0).then { |server| server.addr[1].tap { server.close } }

  before do
    @clients = []
    @shard_ports = Array.new(3) { free_port }
    @coordinator_port = free_port
    @shards = []
    3.times { |i| start_shard(i) }
    start_coordinator
  end

  after do
    @clients.each(&:close)
    @coordinator&.close
    @shards.compact.each(&:close)
  end

  def start_shard(i) = @shards[i] = Transactions::ShardServer.new(i, 3, "#{@dir}/shard-#{i}", port: @shard_ports[i], coordinator: [ "127.0.0.1", @coordinator_port ], sync: false, ask_every: 0.05, in_doubt_after: 0.3)
  def start_coordinator = @coordinator = Transactions::CoordinatorServer.new("#{@dir}/coordinator", port: @coordinator_port, shards: @shard_ports.map { |port| [ "127.0.0.1", port ] }, sync: false)

  def stop_coordinator
    @coordinator.close
    @coordinator = nil
  end

  def client = Transactions::Client.new("127.0.0.1:#{@coordinator_port}", timeout: 8).tap { |one| @clients << one }

  def ask(port, request)
    connection = Transactions::Connection.new("127.0.0.1", port)
    connection.call(request)
  ensure
    connection&.close
  end

  def shard(i) = ask(@shard_ports[i], { "api" => "status" })
  def balances = Array.new(3) { |i| shard(i)["balances"] }.reduce(:merge)
  def locks = Array.new(3) { |i| shard(i)["locks"] }.reduce(:merge)

  def eventually(seconds = 5)
    limit = Transactions.now + seconds
    sleep 0.05 until yield || (Transactions.now > limit && raise("it never happened"))
  end

  it "moves money both ways, once" do
    one = client
    expect(one.transfer("2pc", "A01", "A02", 100, id: "t1")).to eq({ "status" => "committed" })
    expect(one.transfer("2pc", "A01", "A02", 100, id: "t1")).to eq({ "status" => "committed" })
    expect(one.transfer("saga", "A02", "A03", 50)).to eq({ "status" => "done" })
    expect(one.transfer("saga", "A02", "A27", 50)).to eq({ "status" => "compensated", "reason" => "A27 is closed" })
    expect(balances.values_at("A01", "A02", "A03")).to eq([ 900, 1050, 1050 ])
    expect(one.audit.values_at("status", "sum")).to eq([ "read", Transactions::TOTAL ])
  end

  it "has shards ask about what they promised, and abort what was never decided" do
    tx = "lost~abc"
    ask(@shard_ports[1], { "api" => "prepare", "tx" => tx, "ops" => [ [ "A01", -100 ] ] })
    stop_coordinator
    sleep 0.6
    expect(locks).to eq({ "A01" => tx }) # nobody to ask
    start_coordinator
    eventually { locks.empty? }
    expect(balances["A01"]).to eq(1000)
  end

  it "commits after a restart what was decided before it" do
    tx = "t9~abc"
    ask(@shard_ports[1], { "api" => "prepare", "tx" => tx, "ops" => [ [ "A01", -100 ] ] })
    ask(@shard_ports[2], { "api" => "prepare", "tx" => tx, "ops" => [ [ "A02", 100 ] ] })
    stop_coordinator
    journal = Transactions::Journal::Disk.new("#{@dir}/coordinator/journal") # as if it died right after writing it
    journal.append({ "t" => "commit", "tx" => tx, "id" => "t9", "shards" => [ 1, 2 ] })
    journal.wait
    journal.close
    start_coordinator
    eventually { locks.empty? }
    expect(balances.values_at("A01", "A02")).to eq([ 900, 1100 ])
    expect(client.transfer("2pc", "A01", "A02", 100, id: "t9")).to eq({ "status" => "committed" })
    expect(balances.values_at("A01", "A02")).to eq([ 900, 1100 ])
  end

  it "aborts without a shard, and a saga waits for it" do
    @shards[2].close
    @shards[2] = nil
    one = client
    expect(one.transfer("2pc", "A01", "A02", 100)).to eq({ "status" => "aborted", "reason" => "shard 2 doesn't answer" })
    saga = Thread.new { client.transfer("saga", "A01", "A02", 100) }
    eventually { shard(1)["balances"]["A01"] == 900 } # taken; the rest waits for shard 2
    start_shard(2)
    expect(saga.value).to eq({ "status" => "done" })
    expect(balances.values_at("A01", "A02")).to eq([ 900, 1100 ])
  end

  it "lets an older transaction wait for a lock instead of giving up" do
    ask(@shard_ports[1], { "api" => "prepare", "tx" => "young~1", "ops" => [ [ "A01", -1 ] ], "born" => 2000.0 })
    older = Thread.new do
      started = Transactions.now
      [ ask(@shard_ports[1], { "api" => "prepare", "tx" => "old~1", "ops" => [ [ "A01", -1 ] ], "born" => 1000.0 })["vote"], Transactions.now - started ]
    end
    sleep 0.2
    ask(@shard_ports[1], { "api" => "abort", "tx" => "young~1" })
    vote, took = older.value
    expect(vote).to eq("yes")
    expect(took).to be < 0.4 # woken up by the release, not by its time running out
  end

  it "answers nothing that isn't on its disk yet" do
    Recording.events = Queue.new
    one = client
    3.times { one.transfer("2pc", "A01", "A02", 1) }
    one.transfer("saga", "A01", "A02", 1)
    events = Array.new(Recording.events.size) { Recording.events.pop }
    Recording.events = nil
    expect(events.count { |_, name| name.is_a?(String) }).to be > 10
    # Not these: a lost abort is presumed anyway, a lost "done" only means telling the
    # shards again, and a saga whose end is lost runs again with the same answers.
    later = %w[abort done saga_end]
    events.group_by(&:first).each_value do |list|
      unsynced = nil
      list.each do |_, name|
        expect(unsynced).to be_nil, "sent before #{unsynced} was on the disk" if name == :send
        if name == :wait then unsynced = nil
        elsif name.is_a?(String) && !later.include?(name) then unsynced ||= name
        end
      end
    end
  end

  it "refuses nonsense" do
    expect { ask(@coordinator_port, { "api" => "transfer", "id" => "x" }) }.to raise_error(Transactions::Refused, /a transfer is/)
    expect { ask(@coordinator_port, { "api" => "failpoint", "at" => "never" }) }.to raise_error(Transactions::Refused, /a failpoint is/)
    expect { ask(@coordinator_port, { "api" => "dance" }) }.to raise_error(Transactions::Refused, "unknown api")
    expect { ask(@shard_ports[0], { "api" => "prepare", "tx" => "x~1", "ops" => [ [ "A01", 1 ] ] }) }.to raise_error(Transactions::Refused, /pairs of this shard/)
    expect { ask(@shard_ports[0], { "api" => "commit", "tx" => "x~1" }) }.to raise_error(Transactions::Refused, /wasn't prepared/)
    http = TCPSocket.new("127.0.0.1", @coordinator_port)
    http.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    expect([ "", :reset ]).to include(begin
      http.read
    rescue Errno::ECONNRESET
      :reset
    end)
    expect { Transactions::ShardServer.new(0, 3, "#{@dir}/shard-0", port: 0, coordinator: [ "127.0.0.1", 1 ]) }.to raise_error(Transactions::Refused, /another process/)
  end
end
