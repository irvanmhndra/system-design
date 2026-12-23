require "rails_helper"

RSpec.describe "Seats and money" do
  def outcomes(results) = results.map { |result| result.is_a?(AppError) ? result.code : result.class.name }.tally

  describe "holding" do
    it "gives one seat to one of 20 people" do
      seat = seats.first
      users = Array.new(20) { |i| user("u#{i}") }
      expect(outcomes(race(20) { |i| hold(seat, as: users[i]) })).to eq("Order" => 1, "seats_taken" => 19)
      expect(Order.count).to eq(1)
    end

    it "takes all the seats or none" do
      hold(seats[1])
      expect { hold(seats[0], seats[1], as: budi) }.to raise_error(AppError, /someone else/)
      expect(seats[0].status).to eq("available")
    end

    it "never deadlocks on the same seats in opposite order" do
      a, b = seats.first(2)
      users = Array.new(8) { |i| user("u#{i}") }
      results = race(8) { |i| hold(*(i.even? ? [ a, b ] : [ b, a ]), as: users[i]) }
      expect(outcomes(results)).to eq("Order" => 1, "seats_taken" => 7)
    end

    it "says no at once instead of waiting for someone who's busy with the seat" do
      seat = seats.first
      budi
      Seat.transaction do
        Seat.lock.find(seat.id)
        thread = Thread.new { ActiveRecord::Base.connection_pool.with_connection { hold(seat, as: budi) rescue $!.code } }
        expect(thread.join(2)&.value).to eq("seats_taken")
      end
    end

    it "spreads people who all want the best seats" do
      users = Array.new(5) { |i| user("u#{i}") }
      event
      results = race(5) { |i| HoldSeats.best(event:, user: users[i], section: "A", quantity: 1) }
      expect(outcomes(results)).to eq("Order" => 5)
    end

    it "finds neighbours only, not the end of one row and the start of the next" do
      hold(*seats.values_at(0, 1, 2, 3))
      hold(*seats.values_at(6, 7, 8, 9), as: budi)
      expect { HoldSeats.best(event:, user: user("citra"), section: "A", quantity: 2) }.to raise_error(AppError, /no 2 seats/)
    end

    it "keeps to the limit per person with two tabs open" do
      ana
      tabs = seats.each_slice(3).first(2)
      expect(outcomes(race(2) { |i| hold(*tabs[i]) })).to eq("Order" => 1, "order_open" => 1)
      pay(Order.first)
      expect { hold(*seats.last(2)) }.to raise_error(AppError, /at most 4/)
      expect(hold(seats.last)).to be_persisted
    end

    it "counts an order that's being paid at that very moment" do
      order = hold(*seats.first(3))
      order.update_columns(status: "paying")
      paid = Queue.new
      other = nil
      Order.transaction do
        Order.where(id: order.id).update_all(status: "paid")
        other = Thread.new { ActiveRecord::Base.connection_pool.with_connection { hold(*seats.last(3)) rescue paid << $! } }
        sleep 0.2 # it's now waiting for our commit
      end
      other.join(5)
      expect(paid.pop(timeout: 1)&.code).to eq("limit_reached")
    end
  end

  describe "running out of time" do
    it "lets others take the seat before any cleanup ran" do
      order = hold(seats.first)
      run_out(order)
      taken = hold(seats.first, as: budi)
      ExpireOrdersJob.new.perform
      expect(order.reload.status).to eq("expired")
      expect(seats.first.order_id).to eq(taken.id)
      expect { pay(order) }.to raise_error(AppError, /time to pay/)
    end

    it "lets you order again right away" do
      run_out(hold(seats.first))
      expect(hold(seats.last)).to be_persisted
    end

    it "never charges for a seat someone else just got" do
      order = hold(seats.first)
      Seat.where(order_id: order.id).update_all(held_until: 1.second.ago) # the clocks disagree
      hold(seats.first, as: budi)
      expect { pay(order) }.to raise_error(AppError, /time to pay/)
      expect(FakeCharge.count).to eq(0)
      expect(order.reload.status).to eq("pending")
    end

    it "keeps the seats while the payment is running" do
      order = hold(seats.first)
      allow(Gateway).to receive(:charge).and_wrap_original do |original, **options|
        run_out(order)
        ExpireOrdersJob.new.perform
        expect { hold(seats.first, as: budi) }.to raise_error(AppError, /someone else/)
        original.call(**options)
      end
      expect(pay(order).status).to eq("paid")
      expect(seats.first.status).to eq("sold")
    end
  end

  describe "paying" do
    it "charges once when the button is pressed 5 times at once" do
      order = hold(seats.first)
      race(5) { pay(Order.find(order.id)) }
      expect(FakeCharge.count).to eq(1)
      expect(order.reload.status).to eq("paid")
    end

    it "lets you try another card, on the same clock" do
      order = hold(seats.first)
      expect { pay(order, card: "tok_declined") }.to raise_error(AppError, /declined/)
      expect(order.reload.status).to eq("pending")
      expect(seats.first.held_until).to eq(order.expires_at)
      expect(pay(order).status).to eq("paid")
    end

    def settle_later
      Order.where(status: "paying").update_all(updated_at: 2.minutes.ago)
      SettlePaymentsJob.new.perform
    end

    it "finds out later that the money was taken" do
      order = pay(hold(seats.first), card: "tok_timeout")
      expect(order.status).to eq("paying")
      SettlePaymentsJob.new.perform
      expect(order.reload.status).to eq("paying") # too early to ask
      settle_later
      expect(order.reload.status).to eq("paid")
      expect(seats.first.status).to eq("sold")
    end

    it "finds out later that it wasn't, and then makes sure it never is" do
      order = pay(hold(seats.first), card: "tok_lost")
      key = order.payment_key
      settle_later
      expect(order.reload.status).to eq("pending")
      # The lost request arrives after all.
      expect { Gateway.charge(key:, amount_cents: 1000, card: "tok_visa") }.to raise_error(Gateway::Declined)
      expect(pay(order).status).to eq("paid") # a new attempt, a new key
    end
  end

  describe "when something else is down" do
    it "says paid when the money was taken, also if the line can't be told" do
      order = hold(seats.first)
      allow(Sidekiq).to receive(:redis).and_raise(RedisClient::CannotConnectError)
      expect(pay(order).status).to eq("paid")
    end

    it "doesn't let payments without an answer fill the waiting room" do
      event.update!(shoppers: 1)
      [ ana, budi ].each { |person| WaitingRoom.join(event, person) }
      order = pay(hold(seats.first), card: "tok_lost")
      expect(WaitingRoom.inside?(event, budi)).to be(true)
      Order.update_all(updated_at: 2.minutes.ago)
      SettlePaymentsJob.new.perform
      expect(pay(order.reload).status).to eq("paid") # paying again needs no turn
    end

    it "settles the other payments when the gateway doesn't answer about one" do
      orders = [ pay(hold(seats[0]), card: "tok_timeout"), pay(hold(seats[1], as: budi), card: "tok_timeout") ].sort_by(&:id)
      Order.update_all(updated_at: 2.minutes.ago)
      allow(Gateway).to receive(:settle).and_call_original
      allow(Gateway).to receive(:settle).with(orders.first.payment_key).and_raise(Gateway::Unknown)
      SettlePaymentsJob.new.perform
      expect(orders.map { |order| order.reload.status }).to eq(%w[paying paid])
    end
  end

  describe WaitingRoom do
    before { event.update!(shoppers: 2) }

    def status(name) = described_class.look(event, user(name)).then { |answer| [ answer.status, answer.place ] }

    it "lets 2 in and the others wait in order" do
      %w[a b c d].each { |name| described_class.join(event, user(name)) }
      expect(%w[a b c d].map { |name| status(name) }).to eq([ [ "inside", nil ], [ "inside", nil ], [ "waiting", 1 ], [ "waiting", 2 ] ])
      described_class.join(event, user("d"))
      expect(status("d")).to eq([ "waiting", 2 ]) # joining again changes nothing
      described_class.leave(event.id, user("a").id)
      expect([ status("d"), status("c") ]).to eq([ [ "waiting", 1 ], [ "inside", nil ] ])
    end

    it "gives up on people who don't show up, sooner than on those who do" do
      %w[a b c d].each { |name| described_class.join(event, user(name)) }
      described_class.leave(event.id, user("a").id)
      described_class.leave(event.id, user("b").id)
      expect(status("d")).to eq([ "inside", nil ]) # c was called too, but never asks
      described_class.join(event, user("e"))
      travel_to(1.minute.from_now) do
        expect(status("e")).to eq([ "inside", nil ])
        expect(status("d")).to eq([ "inside", nil ])
        expect(status("c")).to eq([ "outside", nil ])
      end
    end

    it "opens nothing before the sale, and draws lots for those who came early" do
      event.update!(on_sale_at: 1.hour.from_now)
      names = ("a".."j").to_a
      names.each { |name| described_class.join(event, user(name)) }
      expect(names.map { |name| status(name).last }.sort).to eq((1..10).to_a)
      expect(names.sort_by { |name| status(name).last }).not_to eq(names) # 1 in 3.6 million to fail
      travel_to(2.hours.from_now) do
        described_class.join(event, user("late"))
        expect(status("late").last).to eq(9)
      end
    end

    it "never lets in more than fit, with everybody asking at once" do
      users = Array.new(10) { |i| user("u#{i}") }
      expect(race(10) { |i| described_class.join(event, users[i]).status }.tally).to eq("inside" => 2, "waiting" => 8)
    end
  end
end
