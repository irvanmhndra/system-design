require "rails_helper"

RSpec.describe "Payments" do
  let(:shop) { merchant }

  it "takes a payment and books who gets what" do
    payment = pay(shop, 1000)
    expect(payment.attributes.values_at("status", "captured_amount", "fee")).to eq([ "captured", 1000, 30 ]) # 2% + 10
    expect(ledger).to eq("provider_receivable" => 1000, "pending" => -970, "fee_revenue" => -30)
    expect(balance(shop)).to eq([ 970, 0 ])
    expect(shop.events.pluck(:kind)).to eq([ "payment.captured" ])
  end

  it "rounds fees half up, and never takes more than there is" do
    expect([ 25, 24, 75, 5 ].map { |amount| Merchant.new(fee_bps: 200, fee_fixed: 0).fee_for(amount) }).to eq([ 1, 0, 2, 0 ])
    expect(Merchant.new(fee_bps: 200, fee_fixed: 10).fee_for(3)).to eq(3)
    expect(pay(shop, 3).fee).to eq(3)
    expect(balance(shop)).to eq([ 0, 0 ])
  end

  it "moves no money for a declined card" do
    payment = pay(shop, source: "tok_declined")
    expect([ payment.status, payment.failure_code, ledger ]).to eq([ "failed", "card_declined", {} ])
  end

  it "reserves first and takes a part later" do
    payment = pay(shop, 1000, capture: false)
    expect([ payment.status, ledger ]).to eq([ "authorized", {} ])
    ask(shop) { Requests.capture(payment, amount: 400) }
    expect(payment.reload.attributes.values_at("status", "captured_amount", "fee")).to eq([ "captured", 400, 18 ])
    expect { ask(shop) { Requests.void(payment) } }.to raise_error(AppError, /captured, not authorized/)
    expect(charges.map { |op| op[:amount] }).to eq([ 400 ])
  end

  it "goes back to authorized when a capture fails" do
    payment = pay(shop, capture: false, source: "tok_capture_fails")
    ask(shop) { Requests.capture(payment, amount: nil) }
    expect(payment.reload.attributes.values_at("status", "failure_code")).to eq([ "authorized", "capture_failed" ])
    ask(shop) { Requests.void(payment) }
    expect(payment.reload.status).to eq("canceled")
  end

  it "lets only one of capture and void through" do
    5.times do
      payment = pay(shop, capture: false)
      results = race(4) { |i| ask(shop) { i.even? ? Requests.capture(Payment.find(payment.id), amount: nil) : Requests.void(Payment.find(payment.id)) } }
      expect(results.count { |r| r.is_a?(Operation) }).to eq(1)
      expect(results.grep(String).uniq).to eq([ "conflict" ])
    end
  end

  describe "when the provider doesn't answer" do
    # The money was taken in all of these but tok_lost and tok_down, where it is taken later.
    %w[tok_timeout tok_lost tok_error tok_down].each do |source|
      it "charges once with #{source}" do
        payment = pay(shop, source:)
        expect([ payment.status, balance(shop) ]).to eq([ "processing", nil ])
        work
        expect([ payment.reload.status, balance(shop), charges.size ]).to eq([ "captured", [ 970, 0 ], 1 ])
      end
    end

    it "asks again and again, then calls a person, and never guesses" do
      Pay.settings.max_attempts = 3
      payment = pay(shop, source: "tok_unsure")
      work
      operation = payment.operations.first
      expect(operation.reload.attributes.values_at("status", "attempts", "next_attempt_at", "last_error")).to eq([ "pending", 3, nil, "Net::ReadTimeout" ])
      expect(payment.reload.status).to eq("processing")
      expect(discrepancies).to eq([ [ "no_answer", operation.uid ] ])

      provider.close_report # the provider's books know it
      Reconcile.run
      expect([ payment.reload.status, discrepancies ]).to eq([ "captured", [] ])
    end

    it "finds what a process left behind when it died before asking" do
      operation, = Idempotency.run(shop, "k", 1) { Requests.payment(shop, amount: 1000, currency: "USD", source: "tok_ok", description: nil, capture: true) }
      expect(Operations.work_one).to be_nil # somebody has the lease
      travel(Pay.settings.lease_seconds + 1) { expect(Operations.work_one).to eq(operation) }
      expect(operation.payment.reload.status).to eq("captured")
    end

    it "waits longer each time" do
      waits = Array.new(5) { |i| Array.new(50) { Pay.backoff(2, i + 1) }.minmax }
      expect(waits.map { |min, max| [ min.floor, max.ceil ] }).to all(satisfy { |min, max| min < max })
      expect(waits[4][0]).to be > waits[1][1]
      expect(Pay.backoff(2, 500)).to be <= 4500
    end

    it "doesn't take a wrong key or a rate limit for a no" do
      Pay.settings.provider_secret = "wrong"
      payment = pay(shop)
      expect([ payment.status, payment.operations.first.last_error ]).to eq([ "processing", "HTTP 401" ])
    end
  end

  describe "asking twice" do
    it "gives the same payment for the same key, also at the same moment" do
      results = race(8) { pay(shop, key: "order-1") }
      expect(results.map(&:id).uniq.size).to eq(1)
      expect([ Payment.count, charges.size, results.first.reload.status ]).to eq([ 1, 1, "captured" ])
    end

    it "keeps the keys of merchants apart" do
      expect(pay(shop, key: "1")).not_to eq(pay(merchant, key: "1"))
    end

    it "frees the key when the request is refused" do
      payment = pay(shop, capture: false)
      try = -> { ask(shop, "refund-1") { Requests.refund(payment, amount: nil) } }
      expect { try.call }.to raise_error(AppError, /only a captured/)
      ask(shop) { Requests.capture(payment, amount: nil) }
      expect(try.call.status).to eq("succeeded")
    end

    it "books an outcome once, however many report it" do
      payment = pay(shop, source: "tok_timeout")
      operation = payment.operations.first
      result = ProviderClient::Result.new(outcome: :succeeded, ref: "prv_1", code: nil)
      expect(race(6) { Settle.call(operation.id, result) }.tally).to eq(true => 1, false => 5)
      expect(balance(shop)).to eq([ 970, 0 ])
      expect(shop.events.count).to eq(1)
    end
  end

  describe "refunds" do
    it "gives back in parts, up to what was captured; our fee stays" do
      payment = pay(shop, 1000)
      refund(payment, 300)
      expect { refund(payment, 701) }.to raise_error(AppError, /at most 700/)
      refund(payment)
      expect(payment.reload.refunded_amount).to eq(1000)
      expect { refund(payment) }.to raise_error(AppError, /everything is refunded/)
      expect(ledger).to eq("fee_revenue" => -30, "pending" => 30)
      release
      expect(balance(shop)).to eq([ 0, -30 ])
    end

    it "never gives back more, when many ask at once" do
      payment = pay(shop, 1000)
      results = race(6) { refund(Payment.find(payment.id), 300) }
      expect(results.grep(Operation).size).to eq(3)
      expect(payment.reload.refunded_amount).to eq(900)
    end

    it "takes the money from the merchant before the provider answers" do
      payment = pay(shop, 1000)
      release
      provider.chaos = 1.0
      operation = refund(payment, 600)
      expect([ operation.status, balance(shop) ]).to eq([ "pending", [ 0, 370 ] ])
      provider.chaos = 0
      expect { payout(shop, 371) }.to raise_error(AppError, /available balance is 370/)
      expect { refund(payment, 401) }.to raise_error(AppError, /at most 400/)
      work
      expect([ operation.reload.status, balance(shop) ]).to eq([ "succeeded", [ 0, 370 ] ])
    end

    it "gives it back to the merchant when the refund fails, wherever the money is by then" do
      payment = pay(shop, 1000, source: "tok_refund_fails")
      refund(payment, 600)
      expect(balance(shop)).to eq([ 970, 0 ])
      operation, = Idempotency.run(shop, "k", 1) { Requests.refund(payment, amount: 600) } # not sent yet
      release
      expect(balance(shop)).to eq([ 0, 370 ])
      Operations.perform(operation)
      expect(balance(shop)).to eq([ 0, 970 ])
      expect(payment.reload.refunded_amount).to eq(0)
    end
  end

  describe "payouts" do
    before { pay(shop, 1000) }

    it "pays only what is available" do
      expect { payout(shop, 1) }.to raise_error(AppError, /available balance is 0/)
      expect(Release.work_one).to be_nil # too early
      release
      expect(payout(shop, 970).status).to eq("succeeded")
      expect(balance(shop)).to eq([ 0, 0 ])
      expect(ledger).to eq("provider_receivable" => 1000, "fee_revenue" => -30, "bank" => -970)
    end

    it "doesn't pay twice, when many ask at once" do
      release
      results = race(6) { payout(shop, 400) }
      expect(results.grep(Operation).size).to eq(2)
      expect(results.grep(String).uniq).to eq([ "insufficient_balance" ])
      expect(balance(shop)).to eq([ 0, 170 ])
    end

    it "gives the money back when the bank refuses" do
      release
      expect(payout(shop, 666).status).to eq("failed")
      expect(balance(shop)).to eq([ 0, 970 ])
      expect(shop.events.last.kind).to eq("payout.failed")
    end

    it "releases each payment once, while refunds go on" do
      payments = Array.new(6) { pay(shop, 1000) }
      Payment.update_all(available_at: 1.second.ago)
      race(8) { |i| i < 4 ? (nil while Release.work_one) : refund(Payment.find(payments[i - 4].id), 500) }
      # A payment a refund held locked was skipped (SKIP LOCKED); the job's
      # next run releases it, as it would in production.
      nil while Release.work_one
      expect(balance(shop)).to eq([ 0, 7 * 970 - 4 * 500 ])
    end
  end
end
