require "puma"
require "puma/server"
require_relative "spec_helper"

RSpec.describe Storage::Api do
  let(:api) { Rack::MockRequest.new(Rack::Lint.new(described_class.new(gateway))) }

  it "stores and returns files" do
    answer = api.put("/photos/2026/caf%C3%A9.jpg", input: "x" * 2500, "CONTENT_TYPE" => "image/jpeg")
    expect(answer.status).to eq(200)
    answer = api.get("/photos/2026/caf%C3%A9.jpg")
    expect([ answer.status, answer.body, answer["content-type"] ]).to eq([ 200, "x" * 2500, "image/jpeg" ])
    expect(JSON.parse(api.get("/photos?delimiter=/").body)["folders"]).to eq(%w[2026/])
    expect(api.head("/photos/2026/caf%C3%A9.jpg")["content-length"]).to eq("2500")
    expect(api.delete("/photos/2026/caf%C3%A9.jpg").status).to eq(204)
    expect(api.get("/photos/2026/caf%C3%A9.jpg").status).to eq(404)
  end

  it "answers ranges" do
    api.put("/photos/a", input: (0..9).to_a.join)
    answer = api.get("/photos/a", "HTTP_RANGE" => "bytes=3-5")
    expect([ answer.status, answer.body, answer["content-range"] ]).to eq([ 206, "345", "bytes 3-5/10" ])
    expect(api.get("/photos/a", "HTTP_RANGE" => "bytes=-2").body).to eq("89")
    expect(api.get("/photos/a", "HTTP_RANGE" => "bytes=20-").status).to eq(416)
    api.put("/photos/empty", input: "")
    expect(api.get("/photos/empty").then { [ it.status, it.body ] }).to eq([ 200, "" ])
  end

  it "uploads in parts" do
    upload = JSON.parse(api.post("/photos/big?uploads").body)["upload"]
    etags = %w[one two].each_with_index.map { |body, n| { number: n + 1, etag: JSON.parse(api.put("/photos/big?upload=#{upload}&part=#{n + 1}", input: body).body)["etag"] } }
    expect(api.post("/photos/big?upload=#{upload}", input: "nonsense").status).to eq(422)
    expect(api.post("/photos/big?upload=#{upload}", input: JSON.generate(etags)).status).to eq(200)
    expect(api.get("/photos/big").body).to eq("onetwo")
  end

  it "says what is wrong" do
    expect(api.put("/P/a", input: "x").status).to eq(422)
    expect(api.put("/photos/#{"a" * 1025}", input: "x").status).to eq(422)
    expect(api.get("/photos?delimiter=ab").status).to eq(422)
    expect(api.get("/photos/%FF").status).to eq(422)
    expect(api.get("/photos/%00").status).to eq(422)
    expect(api.post("/photos/a").status).to eq(405)
    api.put("/photos/a", input: "x")
    nodes.values.first(5).each { it.off = true }
    expect { expect(api.get("/photos/a").status).to eq(503) }.to output.to_stderr
  end
end

RSpec.describe Storage::NodeClient do
  it "is a node, seen through HTTP" do
    server = Puma::Server.new(Storage::NodeServer.new(Storage::Node.new("n", @dir)))
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    client = described_class.new("n", port)
    one, two = "1" * 16, "\xff\x00".b * 8
    client.put(one, "hello")
    client.put(two, "\x00\xff".b)
    expect([ client.get(one), client.get(two), client.check([ two, "3" * 16 ]) ]).to eq([ "hello", "\x00\xff".b, [ two ] ])
    client.delete([ one ])
    expect { client.get(one) }.to raise_error(Storage::NotFound)
    expect { client.put(one, "again") }.to raise_error(Storage::Invalid)
    expect(client.stats).to include(shards: 1)
    expect(client.compact).to eq(0)
    server.stop(true)
    expect { described_class.new("n", port).get(two) }.to raise_error(Storage::Unavailable)
  end
end
