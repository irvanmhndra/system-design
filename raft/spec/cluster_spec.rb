# Three real servers over TCP, in this process.

# Notes, in the threads that do them, what was written, synced and sent.
module Recording
  class << self
    attr_accessor :events
  end

  def self.note(name) = events&.push([ Thread.current, name ])
end
Raft::Storage::Disk.prepend(Module.new do
  %i[append truncate save_state sync].each { |name| define_method(name) { |*args| Recording.note(name).then { super(*args) } } }
end)
Raft::Sender.prepend(Module.new { define_method(:push) { |message| Recording.note(:send).then { super(message) } } })

RSpec.describe "Cluster" do
  IDS = [ 1, 2, 3 ].freeze

  before do
    @ports = IDS.to_h { |id| [ id, TCPServer.new("127.0.0.1", 0).then { |server| server.addr[1].tap { server.close } } ] }
    @addresses = IDS.to_h { |id| [ id, [ "127.0.0.1", @ports[id] ] ] }
    @failures = Queue.new
    @servers = {}
    @clients = []
    IDS.each { |id| start(id) }
  end

  after do
    @clients.each(&:close)
    @servers.each_value(&:close)
    expect(@failures.size).to eq(0)
  end

  def start(id, **) = @servers[id] = Raft::Server.new(id, IDS, @addresses, "#{@dir}/#{id}", port: @ports[id], tick: 0.02, compact: 40, sync: false, on_failure: ->(error) { @failures << error }, **)
  def stop(id) = @servers.delete(id).close
  def client = Raft::Client.new(IDS.map { |id| "127.0.0.1:#{@ports[id]}" }.join(","), timeout: 5).tap { |one| @clients << one }

  def ask(id, request)
    connection = Raft::Connection.new("127.0.0.1", @ports[id])
    connection.call(request)
  ensure
    connection&.close
  end

  def status(id) = ask(id, { "api" => "status" })

  def eventually(seconds = 8)
    limit = Raft.now + seconds
    until (result = yield)
      raise "it never happened" if Raft.now > limit

      sleep 0.05
    end
    result
  end

  def leader = eventually { @servers.keys.map { |id| status(id) rescue nil }.compact.select { |one| one["role"] == "leader" }.max_by { |one| one["term"] }&.fetch("id") }
  def agree? = @servers.keys.map { |id| status(id).values_at("applied", "digest") }.uniq.size == 1

  it "agrees on writes, wherever they are sent" do
    one = client
    expect(one.put("a", "1")).to eq({ "ok" => true })
    expect(one.cas("a", "1", "2")).to eq({ "ok" => true })
    expect(one.cas("a", "1", "3")).to eq({ "ok" => false, "value" => "2" })
    expect(one.delete("a")).to eq({ "ok" => true })
    20.times { |i| client.put("k#{i % 3}", "v#{i}") }
    expect(one.get("k2")).to eq("v17")
    expect(one.get("a")).to be_nil
    eventually { agree? }
  end

  it "doesn't write twice what is sent twice" do
    id = leader
    command = { "op" => "cas", "key" => "k", "expect" => nil, "value" => "a", "client" => "me", "seq" => 1 }
    2.times { expect(ask(id, { "api" => "write", "command" => command })).to eq({ "result" => { "ok" => true } }) }
    expect(ask(id, { "api" => "write", "command" => command.merge("seq" => 2) })).to eq({ "result" => { "ok" => false, "value" => "a" } })
  end

  it "goes on without its leader, and the leader catches up" do
    one = client
    one.put("before", "1")
    old = leader
    stop(old)
    expect(one.put("after", "2")).to eq({ "ok" => true })
    expect(leader).not_to eq(old)
    start(old)
    expect(one.get("after")).to eq("2")
    eventually { status(old)["applied"] == status(leader)["applied"] && agree? }
  end

  it "answers no reads from a leader that is cut off" do
    one = client
    one.put("k", "old")
    old = leader
    IDS.each { |id| ask(id, { "api" => "block", "peers" => id == old ? IDS - [ old ] : [ old ] }) }
    expect { ask(old, { "api" => "read", "key" => "k" }) }.to raise_error(Raft::Refused, /timeout|not leader/)
    expect(one.put("k", "new")).to eq({ "ok" => true })
    eventually { status(old)["role"] != "leader" }
    IDS.each { |id| ask(id, { "api" => "block", "peers" => [] }) }
    expect(one.get("k")).to eq("new")
    eventually { agree? }
  end

  it "catches up from a snapshot, and starts from one" do
    lagging = (IDS - [ leader ]).first
    stop(lagging)
    one = client
    one.put("first", "only before the snapshot") # the later writes overwrite every other key
    150.times { |i| one.put("k#{i % 7}", "v#{i}") }
    eventually { status(leader)["snapshot_index"] > 40 }
    start(lagging)
    eventually { status(lagging)["snapshot_index"].positive? && agree? }
    before = status(lagging)
    IDS.each { |id| stop(id) }
    IDS.each { |id| start(id) }
    eventually { (status(lagging)["digest"] == before["digest"]) && agree? }
    expect(one.get("k3")).to eq("v143")
  end

  it "says so when its write was replaced by another leader's" do
    stub_const("Raft::Server::ANSWER_WITHIN", 10)
    old = leader
    others = IDS - [ old ]
    IDS.each { |id| ask(id, { "api" => "block", "peers" => id == old ? others : [ old ] }) }
    lost = Thread.new do
      connection = Raft::Connection.new("127.0.0.1", @ports[old], timeout: 12)
      connection.call({ "api" => "write", "command" => { "op" => "put", "key" => "k", "value" => "lost", "client" => "x", "seq" => 1 } })
    rescue Raft::Refused => e
      e
    ensure
      connection&.close
    end
    sleep 0.1 until lost.status == "sleep"
    new = eventually { others.find { |id| status(id)["role"] == "leader" } }
    ask(new, { "api" => "write", "command" => { "op" => "put", "key" => "k", "value" => "won", "client" => "y", "seq" => 1 } })
    IDS.each { |id| ask(id, { "api" => "block", "peers" => [] }) }
    expect(lost.value).to be_a(Raft::Refused).and have_attributes(code: "lost")
    expect(client.get("k")).to eq("won")
  end

  it "sends nothing that isn't on its disk yet" do
    Recording.events = Queue.new
    one = client
    10.times { |i| one.put("k", i.to_s) }
    stop(leader)
    one.put("k", "after")
    events = Array.new(Recording.events.size) { Recording.events.pop }
    Recording.events = nil
    expect(events.count { |_, name| name == :send }).to be > 20
    events.group_by(&:first).each_value do |list|
      dirty = false
      list.each do |_, name|
        expect(dirty).to be(false) if name == :send
        dirty = name != :sync unless name == :send
      end
    end
  end

  it "refuses nonsense" do
    id = leader
    base = { "op" => "put", "key" => "k", "value" => "v", "client" => "c", "seq" => 1 }
    [ nil, [], base.merge("op" => "drop"), base.merge("key" => "a b"), base.merge("key" => ""), base.merge("value" => 5), base.merge("value" => "x" * 10_001),
      base.merge("client" => "a b"), base.merge("seq" => 0), base.merge("seq" => "1"), base.merge("op" => "cas", "expect" => 5) ].each do |command|
      expect { ask(id, { "api" => "write", "command" => command }) }.to raise_error(Raft::Refused, /a command is/), command.inspect
    end
    expect { ask(id, { "api" => "read", "key" => nil }) }.to raise_error(Raft::Refused, "invalid")
    expect { ask(id, { "api" => "block", "peers" => [ "x" ] }) }.to raise_error(Raft::Refused, "invalid")
    expect { ask(id, { "api" => "dance" }) }.to raise_error(Raft::Refused, "unknown api")
    follower = (IDS - [ id ]).first
    expect { ask(follower, { "api" => "write", "command" => base }) }.to raise_error(Raft::Refused) { |error| expect(error.leader).to eq(id) }
    http = TCPSocket.new("127.0.0.1", @ports[id])
    http.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    expect(http.read).to eq("") rescue Errno::ECONNRESET
  end
end
