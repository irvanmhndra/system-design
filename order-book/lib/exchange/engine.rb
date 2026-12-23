module Exchange
  # The exchange itself: accounts, orders and trades. Commands go in, one after the
  # other, and the same commands always lead to the same state. For that it must not
  # look at a clock, a random number, a file or a second thread; the time is part of
  # the command. This is what makes the journal enough to bring everything back.
  #
  # It never raises for a command that API lets through: a command that breaks it
  # would break it again at every start.
  class Engine
    CASH = 10_000_000 # play money for everybody who comes
    SHARES = 1_000
    REMEMBERED = 1_000 # finished orders of an account
    TRADES = 50 # last ones of a share

    Order = Struct.new(:id, :account, :symbol, :side, :kind, :price, :quantity, :left, :status, :reason, :client_id, :at, :value)
    Holding = Struct.new(:free, :held)
    Account = Struct.new(:id, :name, :digest, :cash, :shares, :orders, :client_ids, :finished)

    class Refused < StandardError
      attr_reader :code

      def initialize(code, message)
        super(message)
        @code = code
      end
    end

    attr_reader :sequence, :accounts, :books

    def initialize
      @sequence = 0
      @trades = 0
      @accounts = {}
      @by_digest = {}
      @books = SYMBOLS.to_h { |symbol| [ symbol, Book.new ] }
      @last_trades = SYMBOLS.to_h { |symbol| [ symbol, [] ] }
    end

    def account_id(digest) = @by_digest[digest]

    # Returns what happened, or {"error" => ...}. A refusal changes nothing but the sequence.
    def apply(command)
      raise ArgumentError, "expected #{@sequence + 1}, got #{command['sequence']}" unless command["sequence"] == @sequence + 1

      @sequence += 1
      case command["do"]
      when "open" then open_account(command)
      when "place" then place(command)
      when "cancel" then cancel(command)
      else raise ArgumentError, "unknown command #{command['do'].inspect}"
      end
    rescue Refused => e
      { "error" => { "code" => e.code, "message" => e.message } }
    end

    def show_account(id)
      account = @accounts.fetch(id)
      { "id" => account.id, "name" => account.name, "cash" => account.cash.to_h.transform_keys(&:to_s),
        "shares" => account.shares.transform_values { |holding| holding.to_h.transform_keys(&:to_s) },
        "orders" => account.orders.values.select { |order| order.status == "open" }.map { |order| show_order(order) } }
    end

    def show_own_order(account_id, id)
      order = @accounts.fetch(account_id).orders[id]
      order ? show_order(order) : { "error" => { "code" => "not_found", "message" => "no such order" } }
    end

    def market(symbol)
      { "symbol" => symbol, "sequence" => @sequence, "buy" => @books[symbol].buy.top(10), "sell" => @books[symbol].sell.top(10), "trades" => @last_trades[symbol].dup }
    end

    # Everything, as plain JSON. Open orders in the order of their books, so that the
    # queue at each price comes back as it was.
    def dump
      { "sequence" => @sequence, "trades" => @trades, "last_trades" => @last_trades,
        "accounts" => @accounts.values.map { |a| [ a.id, a.name, a.digest, a.cash.to_a, a.shares.transform_values(&:to_a), a.orders.values.map(&:to_a), a.finished ] },
        "books" => @books.transform_values { |book| [ book.buy, book.sell ].map { |side| [].tap { |ids| side.each { |level| ids.concat(level.orders.each_value.map { |order| [ order.account, order.id ] }) } } } } }
    end

    def self.load(data)
      new.tap { |engine| engine.send(:restore, data) }
    end

    def fingerprint = Digest::SHA256.hexdigest(JSON.generate(dump))

    private

    def restore(data)
      @sequence, @trades, @last_trades = data.values_at("sequence", "trades", "last_trades")
      data["accounts"].each do |id, name, digest, cash, shares, orders, finished|
        orders = orders.to_h { |fields| [ fields[0], Order.new(*fields) ] }
        @accounts[id] = Account.new(id, name, digest, Holding.new(*cash), shares.transform_values { |holding| Holding.new(*holding) }, orders,
                                    orders.each_value.filter_map { |order| [ order.client_id, order.id ] if order.client_id }.to_h, finished)
        @by_digest[digest] = id
      end
      data["books"].each do |symbol, sides|
        sides.zip([ @books[symbol].buy, @books[symbol].sell ]) { |ids, side| ids.each { |account, id| side.add(@accounts[account].orders[id]) } }
      end
    end

    def refuse!(code, message) = raise(Refused.new(code, message))

    def open_account(command)
      refuse!("conflict", "this account exists") if @by_digest.key?(command["digest"])
      id = @sequence
      @accounts[id] = Account.new(id, command["name"], command["digest"], Holding.new(CASH, 0), SYMBOLS.to_h { |symbol| [ symbol, Holding.new(SHARES, 0) ] }, {}, {}, [])
      @by_digest[command["digest"]] = id
      show_account(id)
    end

    def place(command)
      account = @accounts.fetch(command["account"])
      if command["client_id"] && (known = account.orders[account.client_ids[command["client_id"]]])
        # Asked again, because the answer got lost. One order, not two.
        same = %w[symbol side kind price quantity].all? { |field| known[field] == command[field] }
        refuse!("client_id_used", "this client_id belongs to another order") unless same
        return { "order" => show_order(known), "trades" => [], "repeated" => true }
      end

      order = Order.new(@sequence, account.id, *command.values_at("symbol", "side", "kind", "price", "quantity", "quantity"), "open", nil, command["client_id"], command["at"], 0)
      check_kind(order)
      hold(account, order)
      account.orders[order.id] = order
      account.client_ids[order.client_id] = order.id if order.client_id
      trades = match(order, account)
      if order.left.zero?
        finish(order, "filled")
      elsif %w[limit post].include?(order.kind)
        @books[order.symbol].side(order.side).add(order)
      else
        release(order)
        finish(order, "cancelled", trades.empty? ? "nobody_there" : "rest")
      end
      { "order" => show_order(order), "trades" => trades }
    end

    def cancel(command)
      order = @accounts.fetch(command["account"]).orders[command["order"]] or refuse!("not_found", "no such order")
      return { "order" => show_order(order) } if order.status == "cancelled"

      refuse!("too_late", "the order is filled") if order.status == "filled"
      take_out(order, "asked")
      { "order" => show_order(order) }
    end

    # Orders that must not do what they'd do.
    def check_kind(order)
      other = @books[order.symbol].against(order.side)
      case order.kind
      when "post" # only wants to wait, not to trade at once
        refuse!("would_trade", "somebody would trade with this at once") if !other.empty? && other.reaches?(other.best, order.price)
      when "fok" # all of it or nothing
        there = 0
        other.each do |level|
          break if there >= order.quantity || !other.reaches?(level, order.price)

          there += level.orders.each_value.sum { |maker| maker.account == order.account ? 0 : maker.left }
        end
        refuse!("not_enough", "only #{there} there at this price") if there < order.quantity
      end
    end

    # What an order may cost is put aside when it comes, so everything in the book
    # can be paid. Buying at any price has no "may cost"; it pays as it goes.
    def hold(account, order)
      holding, amount = held_for(account, order)
      return if amount.nil?

      refuse!("too_little", order.side == "buy" ? "not enough cash" : "not enough shares") if holding.free < amount
      holding.free -= amount
      holding.held += amount
    end

    def release(order)
      holding, amount = held_for(@accounts[order.account], order)
      return if amount.nil?

      holding.free += amount
      holding.held -= amount
    end

    # For what is left of it.
    def held_for(account, order)
      return [ account.shares[order.symbol], order.left ] if order.side == "sell"

      [ account.cash, order.price && order.price * order.left ]
    end

    # The best price first, and at one price the oldest order first. They trade at the
    # price of the one who was there: who comes and offers more, saves the difference.
    def match(order, account)
      trades = []
      other = @books[order.symbol].against(order.side)
      while order.left.positive? && (level = other.best) && other.reaches?(level, order.price)
        maker = level.orders.each_value.first
        if maker.account == order.account
          # Trading with oneself moves nothing but the price that others see. The
          # newer wish counts.
          take_out(maker, "own_order")
          next
        end
        quantity = [ order.left, maker.left ].min
        quantity = [ quantity, account.cash.free / maker.price ].min if order.side == "buy" && order.price.nil?
        break if quantity.zero?

        trades << trade(order, maker, quantity, other)
      end
      trades
    end

    def trade(order, maker, quantity, side)
      price = maker.price
      [ order, maker ].each do |one|
        account = @accounts[one.account]
        if one.side == "buy"
          if one.price
            account.cash.held -= one.price * quantity
            account.cash.free += (one.price - price) * quantity
          else
            account.cash.free -= price * quantity
          end
          account.shares[one.symbol].free += quantity
        else
          account.shares[one.symbol].held -= quantity
          account.cash.free += price * quantity
        end
        one.value += price * quantity
      end
      side.reduce(maker, quantity)
      order.left -= quantity
      maker.left -= quantity
      if maker.left.zero?
        side.remove(maker)
        finish(maker, "filled")
      end
      @trades += 1
      trade = { "id" => @trades, "price" => price, "quantity" => quantity, "taker" => order.side, "at" => order.at }
      last = @last_trades[order.symbol]
      last.shift if last.size >= TRADES
      last << trade
      trade
    end

    def take_out(order, reason)
      @books[order.symbol].side(order.side).remove(order)
      release(order)
      finish(order, "cancelled", reason)
    end

    def finish(order, status, reason = nil)
      order.status = status
      order.reason = reason
      account = @accounts[order.account]
      account.finished << order.id
      return if account.finished.size <= REMEMBERED

      old = account.orders.delete(account.finished.shift)
      account.client_ids.delete(old.client_id) if old.client_id
    end

    def show_order(order)
      { "id" => order.id, "symbol" => order.symbol, "side" => order.side, "kind" => order.kind, "price" => order.price, "quantity" => order.quantity,
        "filled" => order.quantity - order.left, "status" => order.status, "reason" => order.reason, "client_id" => order.client_id, "at" => order.at,
        "average_price" => order.left == order.quantity ? nil : (order.value.to_f / (order.quantity - order.left)).round(2) }
    end
  end
end
