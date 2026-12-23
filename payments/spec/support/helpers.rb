require "puma"
require "puma/server"
require_relative "../../lib/fake_provider"

# A real HTTP server in this process.
class TestServer
  attr_reader :url

  def initialize(app)
    @server = Puma::Server.new(app, nil, min_threads: 1, max_threads: 30, log_writer: Puma::LogWriter.null, force_shutdown_after: 0)
    port = @server.add_tcp_listener("127.0.0.1", 0).addr[1]
    @url = "http://127.0.0.1:#{port}"
    @server.run
  end

  def stop = @server.stop(true)
end

module PayHelpers
  TABLES = %w[discrepancies settlement_lines settlement_reports events provider_events postings entries accounts idempotency_keys operations payments merchants].freeze

  attr_reader :provider

  def merchant(**attributes)
    @merchants = (@merchants || 0) + 1
    Merchant.create!({ uid: Pay.uid("mer"), name: "Shop #{@merchants}", api_key_digest: Merchant.digest("sk_#{'k' * 20}#{@merchants}"), fee_bps: 200, fee_fixed: 10 }.merge(attributes))
  end

  def key_of(merchant) = "sk_#{'k' * 20}#{merchant.name.split.last}"

  def ask(merchant, key = SecureRandom.uuid, facts = nil, &)
    operation, replayed = Idempotency.run(merchant, key, facts || [ key ], &)
    replayed ? Operations.resume(operation) : Operations.perform(operation)
  end

  def pay(merchant, amount = 1000, source: "tok_ok", capture: true, currency: "USD", key: SecureRandom.uuid)
    ask(merchant, key) { Requests.payment(merchant, amount:, currency:, source:, description: nil, capture:) }.payment.reload
  end

  def refund(payment, amount = nil) = ask(payment.merchant) { Requests.refund(payment, amount:) }
  def payout(merchant, amount) = ask(merchant) { Requests.payout(merchant, amount:, currency: "USD") }

  # As if all waiting times were over.
  def work
    loop do
      Operation.where(status: "pending").where.not(next_attempt_at: nil).update_all(next_attempt_at: 1.second.ago)
      break unless Operations.work_one
    end
  end

  def release
    Payment.where(released_at: nil).where.not(available_at: nil).update_all(available_at: 1.second.ago)
    nil while Release.work_one
  end

  def balance(merchant) = Ledger.balances(merchant).first&.values_at(:pending, :available)
  def ledger = Audit.accounts.to_h { |row| [ row[:kind], row[:balance] ] }.reject { |_, amount| amount.zero? }
  def discrepancies = Discrepancy.open.order(:id).map { |d| [ d.kind, d.reference ] }

  # How often the provider really took the money.
  def charges = provider.operations.values.select { |op| op[:status] == "succeeded" && %w[charge capture].include?(op[:kind]) }

  # N threads released at the same moment.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          yield index
        rescue AppError => e
          e.code
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure do |config|
  config.include PayHelpers
  defaults = nil
  config.before(:suite) do
    defaults = Pay.settings.dup
    defaults.provider_timeout = 0.3
    defaults.settlement_grace = 0
    defaults.allow_private_webhooks = true
  end
  config.before do |example|
    Pay.settings = defaults.dup
    ActiveRecord::Base.connection.execute("TRUNCATE #{PayHelpers::TABLES.join(', ')} RESTART IDENTITY CASCADE")
    @provider = FakeProvider.new(secret: Pay.settings.provider_secret, hang: 0.6)
    @servers = [ TestServer.new(@provider) ]
    Pay.settings.provider_url = @servers.first.url
  end
  config.after do |example|
    # Whatever a spec did: the books must be right.
    problems = Audit.run[:problems]
    @servers.each(&:stop)
    expect(problems).to eq([]) unless example.metadata[:broken_books]
  end
end
