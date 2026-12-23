RSpec.describe Exchange::Engine do
  before { @engine = described_class.new }
  after { check_books(@engine) }

  let!(:ann) { join("Ann") }
  let!(:bob) { join("Bob") }
  let!(:eve) { join("Eve") }

  def account(id) = @engine.show_account(id)
  def cash(id) = account(id)["cash"].values
  def shares(id) = account(id)["shares"]["KOPI"].values
  def order(id, result) = @engine.show_own_order(id, result["order"]["id"])
  def book = @engine.market("KOPI").values_at("buy", "sell")

  it "serves the best price first, then who came first" do
    second = sell(ann, 10, 101)
    first = sell(bob, 10, 100)
    third = sell(ann, 10, 100)
    expect(deals(buy(eve, 25, 101))).to eq([ [ 100, 10 ], [ 100, 10 ], [ 101, 5 ] ])
    expect([ order(bob, first), order(ann, third), order(ann, second) ].map { |o| o["filled"] }).to eq([ 10, 10, 5 ])
    expect(book).to eq([ [], [ [ 101, 5, 1 ] ] ])
  end

  it "keeps the place in the queue after a part was traded" do
    first, second = sell(ann, 10, 100), sell(bob, 10, 100)
    buy(eve, 4, 100)
    buy(eve, 8, 100)
    expect([ order(ann, first)["filled"], order(bob, second)["filled"] ]).to eq([ 10, 2 ])
  end

  it "trades at the price of the one who waited, and gives back the rest" do
    sell(ann, 10, 90)
    result = buy(bob, 10, 100)
    expect(deals(result)).to eq([ [ 90, 10 ] ])
    expect(result["order"]).to include("status" => "filled", "average_price" => 90.0)
    expect([ cash(bob), shares(bob), cash(ann), shares(ann) ]).to eq([ [ 9_999_100, 0 ], [ 1010, 0 ], [ 10_000_900, 0 ], [ 990, 0 ] ])
  end

  it "holds what an order may cost" do
    expect(buy(ann, 1000, 10_001)["error"]["code"]).to eq("too_little")
    waiting = buy(ann, 1000, 10_000)
    expect(cash(ann)).to eq([ 0, 10_000_000 ])
    expect(buy(ann, 1, 1)["error"]["code"]).to eq("too_little")
    expect(sell(bob, 1001, 20_000)["error"]["code"]).to eq("too_little")
    2.times { expect(send_command("cancel", account: ann, order: waiting["order"]["id"])["order"]["status"]).to eq("cancelled") }
    expect(cash(ann)).to eq([ 10_000_000, 0 ])
  end

  it "cancels only what is one's own and still there" do
    mine = sell(ann, 5, 100)["order"]["id"]
    expect(send_command("cancel", account: bob, order: mine)["error"]["code"]).to eq("not_found")
    buy(bob, 2, 100)
    expect(send_command("cancel", account: ann, order: mine)["order"]).to include("status" => "cancelled", "filled" => 2)
    expect(shares(ann)).to eq([ 998, 0 ])
    gone = sell(ann, 5, 100)["order"]["id"]
    buy(bob, 5, 100)
    expect(send_command("cancel", account: ann, order: gone)["error"]["code"]).to eq("too_late")
  end

  it "buys and sells at any price, as far as it goes" do
    expect(buy(ann, 5, kind: "market")["order"]).to include("status" => "cancelled", "reason" => "nobody_there", "average_price" => nil)
    sell(bob, 10, 100)
    sell(bob, 10, 200)
    expect(buy(ann, 30, kind: "market")).to include("order" => include("status" => "cancelled", "reason" => "rest", "filled" => 20, "average_price" => 150.0))
    buy(bob, 3, 50)
    expect(sell(ann, 5, kind: "market")["order"]).to include("filled" => 3)
    expect(shares(ann)).to eq([ 1017, 0 ])
    # As much as the money is good for.
    sell(bob, 100, 3_000_000)
    expect(buy(ann, 100, kind: "market")["order"]["filled"]).to eq(3)
  end

  it "knows orders that don't wait, and orders that only wait" do
    sell(ann, 10, 100)
    expect(buy(bob, 15, 100, kind: "fok")["error"]).to include("code" => "not_enough", "message" => /only 10/)
    expect(buy(bob, 10, 99, kind: "fok")["error"]["code"]).to eq("not_enough")
    expect(buy(bob, 5, 100, kind: "post")["error"]["code"]).to eq("would_trade")
    expect(buy(bob, 5, 99, kind: "post")["order"]["status"]).to eq("open")
    expect(buy(bob, 5, 100, kind: "fok")["order"]["status"]).to eq("filled")
    expect(buy(bob, 15, 100, kind: "ioc")["order"]).to include("status" => "cancelled", "filled" => 5)
    expect(book).to eq([ [ [ 99, 5, 1 ] ], [] ])
    expect(account(bob)["orders"].size).to eq(1)
  end

  it "never lets anybody trade with themself" do
    own = sell(ann, 10, 100)
    sell(bob, 10, 100)
    expect(buy(ann, 15, 100, kind: "fok")["error"]["code"]).to eq("not_enough") # one's own don't count
    result = buy(ann, 10, 100)
    expect(deals(result)).to eq([ [ 100, 10 ] ])
    expect(order(ann, own)).to include("status" => "cancelled", "reason" => "own_order")
    expect(shares(ann)).to eq([ 1010, 0 ])
  end

  it "makes one order from many tries" do
    first = sell(ann, 10, 100, client_id: "a")
    buy(bob, 4, 100)
    again = sell(ann, 10, 100, client_id: "a")
    expect(again).to include("repeated" => true, "trades" => [], "order" => include("id" => first["order"]["id"], "filled" => 4))
    expect(sell(ann, 11, 100, client_id: "a")["error"]["code"]).to eq("client_id_used")
    expect(sell(bob, 10, 100, client_id: "a")["order"]["id"]).not_to eq(first["order"]["id"])
    expect(buy(eve, 1, 1_000_000_000, client_id: "b")["error"]["code"]).to eq("too_little")
    expect(buy(eve, 1, 1, client_id: "b")["order"]["status"]).to eq("open") # refused: nothing happened
  end

  it "forgets old finished orders, not open ones" do
    stub_const("Exchange::Engine::REMEMBERED", 5)
    waiting = sell(ann, 1, 500, client_id: "w")
    first = buy(ann, 1, 1, kind: "ioc", client_id: "first")
    8.times { buy(ann, 1, 1, kind: "ioc") }
    expect(order(ann, first)).to include("error" => include("code" => "not_found"))
    expect(order(ann, waiting)["status"]).to eq("open")
    expect(@engine.accounts[ann].client_ids.keys).to eq([ "w" ])
  end

  it "shows the last trades" do
    sell(ann, 60, 100)
    60.times { buy(bob, 1, 100) }
    expect(@engine.market("KOPI")["trades"].map { |trade| trade["id"] }).to eq((11..60).to_a)
  end

  # The simplest exchange there is: one list, sorted again for each trade.
  def model_match(list, taker)
    trades = []
    loop do
      others = list.select { |o| o[:side] != taker[:side] && (taker[:side] == "buy" ? o[:price] <= taker[:price] : o[:price] >= taker[:price]) }
      best = others.min_by { |o| [ taker[:side] == "buy" ? o[:price] : -o[:price], o[:id] ] }
      break if best.nil? || taker[:left].zero?

      if best[:account] == taker[:account]
        list.delete(best)
        next
      end
      quantity = [ best[:left], taker[:left] ].min
      best[:left] -= quantity
      taker[:left] -= quantity
      list.delete(best) if best[:left].zero?
      trades << [ best[:price], quantity ]
    end
    list << taker if taker[:left].positive?
    trades
  end

  it "does the same as a very simple exchange, for random orders" do
    random = Random.new(RSpec.configuration.seed)
    list, ids, copies = [], [], 0
    2500.times do |i|
      who, side = [ ann, bob, eve ].sample(random:), %w[buy sell].sample(random:)
      if random.rand < 0.3 && ids.any?
        owner, id = ids.sample(random:)
        send_command("cancel", account: owner, order: id)
        list.reject! { |o| o[:id] == id }
      else
        price, quantity = 100 + random.rand(-6..6), random.rand(1..20)
        result = place(who, side, quantity, price)
        next expect(result["error"]["code"]).to eq("too_little") if result["error"]

        taker = { id: result["order"]["id"], account: who, side:, price:, left: quantity }
        ids << [ who, taker[:id] ]
        expect(deals(result)).to eq(model_match(list, taker)), "seed #{RSpec.configuration.seed}, step #{i}"
      end
      check_books(@engine) if (i % 25).zero?
      # A copy from a snapshot goes on exactly like the original.
      next unless (i % 500).zero?

      copy = described_class.load(JSON.parse(JSON.generate(@engine.dump)))
      expect(copy.fingerprint).to eq(@engine.fingerprint)
      @engine = copy
      copies += 1
    end
    expect(copies).to be > 1
    expect(list.map { |o| o[:id] }.sort).to eq(@engine.accounts.values.flat_map { |a| a.orders.values.select { |o| o.status == "open" }.map(&:id) }.sort)
  end
end
