require "rails_helper"

RSpec.describe Deliver do
  let(:received) { Queue.new }
  let(:answers) { [] }
  let(:shop) do
    server = TestServer.new(lambda { |env|
      received << [ env["HTTP_PAY_SIGNATURE"], env["rack.input"].read ]
      [ answers.shift || 200, { "location" => "http://127.0.0.1:1/" }, [ "x" ] ]
    })
    @servers << server
    merchant(webhook_url: "#{server.url}/hooks")
  end

  def due = Event.where(delivery: "pending").update_all(next_attempt_at: 1.second.ago)

  it "sends a signed message for a change, once" do
    payment = pay(shop)
    race(4) { described_class.work_one }
    expect(received.size).to eq(1)
    signature, body = received.pop
    expect(Signature.valid?(signature, shop.webhook_secret, body)).to be(true)
    expect(Signature.valid?(signature, merchant.webhook_secret, body)).to be(false)
    expect(JSON.parse(body)).to include("type" => "payment.captured", "data" => include("id" => payment.uid, "status" => "captured", "version" => 2))
    expect(Event.first.delivery).to eq("delivered")
  end

  it "tries again with the same id, later and later, and gives up" do
    Pay.settings.webhook_attempts = 3
    answers.push(500, 302, 404)
    pay(shop)
    described_class.work_one
    expect(described_class.work_one).to be_nil # not yet
    2.times { due && described_class.work_one }
    expect(Event.first.attributes.values_at("delivery", "attempts", "last_error")).to eq([ "dead", 3, "HTTP 404" ])
    expect(Array.new(3) { JSON.parse(received.pop.last)["id"] }.uniq.size).to eq(1)
  end

  it "isn't held up by a server that doesn't answer" do
    Pay.settings.webhook_timeout = 0.2
    server = TCPServer.new("127.0.0.1", 0)
    pay(merchant(webhook_url: "http://127.0.0.1:#{server.addr[1]}/"))
    started = Time.now
    described_class.work_one
    expect(Time.now - started).to be < 1
    expect(Event.first.last_error).to include("Timeout")
    server.close
  end

  it "says nothing about a change that was rolled back" do
    payment = pay(shop, source: "tok_timeout")
    allow(Event).to receive(:emit).and_wrap_original { |emit, *args| emit.call(*args) && raise(IOError) }
    expect { Settle.call(payment.operations.first.id, ProviderClient::Result.new(outcome: :succeeded, ref: "x", code: nil)) }.to raise_error(IOError)
    expect([ Event.count, Entry.count, payment.reload.status ]).to eq([ 0, 0, "processing" ])
  end

  it "keeps out of private networks" do
    Pay.settings.allow_private_webhooks = false
    pay(shop)
    described_class.work_one
    expect([ received.size, Event.first.last_error ]).to match([ 0, /private address/ ])
    %w[127.0.0.1 10.1.2.3 172.16.0.1 192.168.1.1 169.254.169.254 0.0.0.0 100.64.1.1 ::1 fd00::1 fe80::1%lo0 ::ffff:127.0.0.1 ::ffff:100.64.1.1 224.0.0.1 64:ff9b::7f00:1].each { |ip| expect(SafeAddress.private?(ip)).to be(true), ip }
    %w[8.8.8.8 2606:4700::1111].each { |ip| expect(SafeAddress.private?(ip)).to be(false), ip }
  end
end
