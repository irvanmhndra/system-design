require "puma"
require "rack/mock"
require "socket"
require_relative "../lib/kv_store/http"

RSpec.describe "HTTP" do
  describe KvStore::ClientApp do
    let(:cluster) { SimulatedCluster.new(@dir) }

    after { cluster.finish }

    def call(method, path, body = nil, node: "n1", **options)
      response = Rack::MockRequest.new(described_class.new(cluster[node], **options)).request(method, path, input: body && (body.is_a?(String) ? body : JSON.generate(body)))
      [ response.status, JSON.parse(response.body) ]
    end

    it "writes, reads, replaces and deletes" do
      expect(call("GET", "/kv/cart").first).to eq(404)
      status, saved = call("PUT", "/kv/cart", { value: { "milk" => 1 } })
      expect(status).to eq(200)
      expect(call("PUT", "/kv/cart", { value: { "milk" => 2 }, context: saved["context"] }, node: "n2").first).to eq(200)
      _, found = call("GET", "/kv/cart", node: "n3")
      expect(found["values"]).to eq([ { "milk" => 2 } ])

      expect(call("DELETE", "/kv/cart").first).to eq(400)
      expect(call("DELETE", "/kv/cart?context=#{found['context']}").first).to eq(200)
      status, gone = call("GET", "/kv/cart")
      expect([ status, gone["values"] ]).to eq([ 404, [] ])
      call("PUT", "/kv/cart", { value: "new", context: gone["context"] })
      expect(call("GET", "/kv/cart").last["values"]).to eq([ "new" ])
    end

    # With that context, the next write would silently replace a version nobody read.
    it "gives no context when there are versions the writer hasn't seen" do
      call("PUT", "/kv/cart", { value: "a" })
      _, saved = call("PUT", "/kv/cart", { value: "b" })
      expect(saved).to eq("versions" => 2, "context" => nil)
    end

    it "takes any key and any JSON value" do
      [ "a/b c", "🥚", "%", "a?b" ].each do |key|
        path = "/kv/#{key.b.gsub(/[^a-z]/n) { |byte| format('%%%02X', byte.ord) }}"
        expect(call("PUT", path, { value: nil }).first).to eq(200)
        expect(call("GET", path).last).to include("key" => key, "values" => [ nil ])
      end
    end

    it "explains what is wrong" do
      forged = described_class.pack(cluster["n1"].record("x").context.merge("n1" => -1))
      [
        [ "PUT", "/kv/a", "no json" ], [ "PUT", "/kv/a", "[]" ], [ "PUT", "/kv/a", {} ], [ "PUT", "/kv/a", "\xFF" ],
        [ "PUT", "/kv/a?w=4", { value: 1 } ], [ "GET", "/kv/a?r=0" ], [ "GET", "/kv/a?r=x" ], [ "GET", "/kv/#{'a' * 513}" ],
        [ "GET", "/kv/%FF" ], [ "PUT", "/kv/a", { value: 1, context: "nonsense" } ], [ "PUT", "/kv/a", { value: 1, context: 5 } ],
        [ "PUT", "/kv/a", { value: 1, context: forged } ], [ "PUT", "/kv/a", { value: "x" * 1_100_000 } ], [ "DELETE", "/cluster/n2" ]
      ].each { |request| expect(call(*request).first).to eq(400), request.inspect[0, 80] }
      expect(call("GET", "/nothing").first).to eq(404)
    end

    it "breaks its own network only when told so at the start" do
      expect(call("PUT", "/chaos", { blocked: [ "n2" ] }).first).to eq(404)
      expect(call("PUT", "/chaos", { blocked: [ "n2" ] }, chaos: true)).to eq([ 200, { "blocked" => [ "n2" ] } ])
    end

    it "answers 503 when too few nodes are left" do
      %w[n2 n3 n4 n5].each { |id| cluster.crash(id) }
      expect(call("PUT", "/kv/a", { value: 1 }).first).to eq(503)
      expect(call("GET", "/kv/a").first).to eq(503)
      expect(call("GET", "/kv/a?r=1").last["values"]).to eq([ 1 ]) # "failed" didn't mean "not there"
    end
  end

  describe KvStore::HttpNetwork do
    let(:network) { described_class.new }
    let(:port) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }

    def serve(app)
      @server = Puma::Server.new(app, nil, min_threads: 2, max_threads: 4)
      @server.add_tcp_listener("127.0.0.1", port)
      @server.run
    end

    def call(op, payload = {}) = network.call(from: "n1", address: "127.0.0.1:#{port}", op:, payload:)

    after { @server&.stop(true) }

    it "reaches a real node, also after that node has restarted" do
      cluster = SimulatedCluster.new(@dir)
      serve(KvStore::PeerApp.new(cluster["n2"]))
      cluster["n2"].merge_all("ü" => KvStore::Record::EMPTY.write(dot: [ "x", 1 ], context: {}, value: "é", deleted: false, at: 0).to_h_list)
      expect(call("read", "key" => "ü").first["value"]).to eq("é")
      @server.stop(true)
      serve(KvStore::PeerApp.new(cluster["n2"]))
      expect(call("read", "key" => "ü").first["value"]).to eq("é")
      expect { call("nonsense") }.to raise_error(KvStore::BadRequest)
    end

    it "gives up on a slow node, and never mixes up its late answer with another one" do
      serve(lambda do |env|
        wait = JSON.parse(env["rack.input"].read)["wait"]
        sleep wait
        [ 200, {}, [ JSON.generate([ wait ]) ] ]
      end)
      expect(call("x", "wait" => 0)).to eq(0)
      started = Time.now
      expect { call("x", "wait" => 1.3) }.to raise_error(KvStore::Unreachable)
      expect(Time.now - started).to be < 1.25
      sleep 0.4
      expect(call("x", "wait" => 0)).to eq(0)
    end

    it "says so when nobody is there" do
      expect { call("read") }.to raise_error(KvStore::Unreachable)
    end
  end
end
