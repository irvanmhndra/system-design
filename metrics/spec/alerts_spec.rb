require "puma"
require "puma/server"
require_relative "spec_helper"

RSpec.describe Metrics::Alerts do
  let(:sent) { [] }
  let(:notify) { ->(message) { sent << message } }
  let(:rule) { described_class::Rule.new(name: "Errors", query: query(metric: "errors", window: 5), above: 5, for: 20) }

  def alerts(rules = [ rule ]) = @alerts ||= described_class.new(store, rules, path: File.join(@dir, "alerts.json"), notify:)
  def round(time, value, alerts = self.alerts)
    add(time * 1000, "errors", value, job: "pay") if value
    alerts.evaluate(time * 1000)
  end
  def statuses = sent.map { it[:status] }

  it "waits, fires once, and says when it is over" do
    [ 9, 9, 1, 9, 9, 9, 9, 1, 1 ].each_with_index { |value, n| round(n * 10, value) }
    expect(sent.map { it.slice(:status, :at, :since, :labels) }).to eq([
      { status: "firing", at: 50_000, since: 30_000, labels: { "job" => "pay" } }, { status: "resolved", at: 70_000, since: 30_000, labels: { "job" => "pay" } }
    ])
    expect(sent.map { it[:key] }.uniq.size).to eq(1)
  end

  it "goes on after a restart, and doesn't send again" do
    round(0, 9)
    @alerts = nil
    round(20, 9)
    @alerts = nil
    round(30, 9)
    expect(statuses).to eq([ "firing" ])
    expect(alerts.active.map { it[:state] }).to eq([ "firing" ])
  end

  it "tries again when it couldn't be sent, also that it is over" do
    broken = true
    allow(notify).to receive(:call).and_wrap_original { |original, message| broken ? raise("no network") : original.call(message) }
    expect { [ 9, 9, 9 ].each_with_index { |value, n| round(n * 10, value) } }.to output(/no network/).to_stderr
    broken = false
    round(30, 9)
    broken = true
    expect { round(40, 1) }.to output.to_stderr
    broken = false
    round(50, 1)
    round(60, 1)
    expect(statuses).to eq(%w[firing resolved])
  end

  it "reminds after some hours" do
    4.times { round(it * 5 * 3600, 9) }
    expect(statuses).to eq(%w[firing] * 3)
  end

  it "notices when there is nothing to see" do
    absent = described_class::Rule.new(name: "NoData", query: query(metric: "errors", window: 5), absent: true, for: 10)
    alerts([ rule, absent ])
    round(0, 1)
    round(10, nil)
    round(20, nil)
    expect(sent.map { it.values_at(:name, :status) }).to eq([ %w[NoData firing] ])
    round(30, 1)
    expect(statuses).to eq(%w[firing resolved])
  end
end

RSpec.describe Metrics::Scraper do
  def serve(body, status: 200)
    server = Puma::Server.new(->(_) { [ status, {}, [ body ] ] })
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    (@servers ||= []) << server
    described_class::Target.new(job: "web", host: "127.0.0.1", port:)
  end
  after { @servers&.each { it.stop(true) } }

  def up = all("up").to_h { |labels, samples| [ labels["instance"].split(":")[1].to_i, samples.last[1] ] }

  it "asks everybody, and knows who doesn't answer" do
    good, broken, huge = serve("hits{job=\"liar\"} 5\n"), serve("???"), serve(Array.new(20) { "u{id=\"#{it}\"} 1\n" }.join)
    error = serve("hits 1", status: 500)
    gone = described_class::Target.new(job: "web", host: "127.0.0.1", port: 1)
    expect { described_class.new(store, [ good, broken, huge, error, gone ], most: 10).scrape(1000) }.to output.to_stderr
    expect(up).to eq(good.port => 1.0, broken.port => 0.0, huge.port => 0.0, error.port => 0.0, 1 => 0.0)
    expect(all("hits").keys).to eq([ { "__name__" => "hits", "job" => "web", "instance" => "127.0.0.1:#{good.port}" } ])
    expect(all("u")).to eq({})
  end
end

RSpec.describe Metrics::Api do
  let(:api) { Rack::MockRequest.new(Rack::Lint.new(described_class.new(store, Metrics::Alerts.new(store, [], path: File.join(@dir, "a.json"), notify: nil), clock: -> { 20_000 }))) }

  def post(path, body) = api.post(path, input: JSON.generate(body)).then { [ it.status, JSON.parse(it.body) ] }

  it "answers questions" do
    [ 0, 10, 30 ].each_with_index { |value, n| add(n * 10_000, "hits", value, job: "a") }
    expect(post("/v1/query", metric: "hits", fn: "rate")).to eq([ 200, [ { "labels" => { "job" => "a" }, "value" => 1.5 } ] ])
    expect(post("/v1/range", metric: "hits", from: 0, to: 20_000, step: 10)[1][0]["points"]).to eq([ [ 0, 0.0 ], [ 10_000, 10.0 ], [ 20_000, 30.0 ] ])
    add(20_000, "odd", Float::NAN)
    expect(post("/v1/query", metric: "odd")[1][0]["value"]).to eq("NaN")
    expect(api.get("/metrics").body).to include("metrics_series 2")
    expect(JSON.parse(api.get("/v1/alerts").body)).to eq([])
  end

  it "refuses nonsense, and quickly" do
    from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    post("/v1/range", metric: "a", from: 0, to: 10**12, step: 1)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - from).to be < 1
    expect([ post("/v1/query", []), post("/v1/query", {}), post("/v1/range", metric: "a", from: 0, to: 1), post("/v1/range", metric: "a", from: 0, to: 10**12, step: 1), post("/v1/query", metric: "a", time: "x") ].map(&:first)).to eq([ 422 ] * 5)
    expect(api.post("/v1/query", input: "{").status).to eq(422)
    expect(api.get("/x").status).to eq(404)
  end
end
