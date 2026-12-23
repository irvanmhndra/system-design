require "tmpdir"
require "rack"
require "rack/mock_request"
require_relative "../lib/exchange"

module EngineHelpers
  # Sends one command to @engine.
  def send_command(what, **fields)
    @engine.apply({ "do" => what, "sequence" => @engine.sequence + 1, "at" => @engine.sequence, **fields.transform_keys(&:to_s) })
  end

  def join(name = "x") = send_command("open", name:, digest: SecureRandom.hex)["id"]

  def place(account, side, quantity, price, kind: "limit", symbol: "KOPI", client_id: nil)
    send_command("place", account:, symbol:, side:, kind:, price:, quantity:, client_id:)
  end

  def buy(account, quantity, price = nil, **) = place(account, "buy", quantity, price, **)
  def sell(account, quantity, price = nil, **) = place(account, "sell", quantity, price, **)
  def deals(result) = result.fetch("trades").map { |trade| trade.values_at("price", "quantity") }

  # What must be true after every command.
  def check_books(engine)
    accounts = engine.accounts.values
    expect(accounts.sum { |a| a.cash.free + a.cash.held }).to eq(accounts.size * Exchange::Engine::CASH)
    Exchange::SYMBOLS.each { |s| expect(accounts.sum { |a| a.shares[s].free + a.shares[s].held }).to eq(accounts.size * Exchange::Engine::SHARES) }
    accounts.each do |account|
      open = account.orders.values.select { |order| order.status == "open" }
      buys, sells = open.partition { |order| order.side == "buy" }
      expect(account.cash.held).to eq(buys.sum { |order| order.price * order.left })
      expect(account.shares.transform_values(&:held)).to eq(Exchange::SYMBOLS.to_h { |s| [ s, sells.sum { |order| order.symbol == s ? order.left : 0 } ] })
      expect([ account.cash, *account.shares.values ].flat_map(&:to_a).min).to be >= 0
    end
    engine.books.each_value do |book|
      expect(book.buy.best.price).to be < book.sell.best.price unless book.buy.empty? || book.sell.empty?
      [ book.buy, book.sell ].each { |side| side.each { |level| expect(level.quantity).to eq(level.orders.values.sum(&:left)) } }
    end
  end
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.include EngineHelpers
  config.around do |example|
    Dir.mktmpdir("exchange") do |dir|
      @dir = dir
      example.run
    end
  end
end
