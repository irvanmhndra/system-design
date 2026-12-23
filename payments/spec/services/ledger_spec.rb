require "rails_helper"

RSpec.describe Ledger do
  let(:bank) { Account.platform("bank", "USD") }
  let(:costs) { Account.platform("provider_costs", "USD") }

  it "refuses an entry that doesn't balance, whoever writes it" do
    expect { described_class.post("x", "1", { bank => 100, costs => -99 }) }.to raise_error(ActiveRecord::StatementInvalid, /does not balance/)
    euros = Account.platform("bank", "EUR")
    expect { described_class.post("x", "1", { bank => 100, euros => -100 }) }.to raise_error(ActiveRecord::StatementInvalid, /does not balance/)
    expect([ Entry.count, Posting.count ]).to eq([ 0, 0 ])
  end

  it "books the same thing once" do
    results = race(5) { described_class.post("x", "1", { bank => 100, costs => -100 }) }
    expect(results.tally).to eq(true => 1, false => 4)
    expect(ledger).to eq("bank" => 100, "provider_costs" => -100)
  end

  it "doesn't let anybody change what was booked" do
    described_class.post("x", "1", { bank => 100, costs => -100 })
    expect { Posting.update_all(amount: 5) }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    expect { Posting.delete_all }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    expect { Entry.update_all(kind: "y") }.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "keeps running balances right when many write at once, in any order" do
    shops = [ merchant, merchant ].map { |m| Account.for(m.id, "available", "USD") }
    race(8) { |i| 10.times { |n| described_class.post("x", "#{i}-#{n}", { shops[i % 2] => 5, shops[1 - i % 2] => -3, bank => -2 }) } }
    expect(shops.map { |a| a.reload.balance }).to eq([ 80, 80 ])
  end

  it "notices when the books don't agree", :broken_books do
    shop = pay(merchant).merchant
    expect(Audit.run[:ok]).to be(true)
    Account.where(merchant_id: shop.id).update_all("balance = balance - 1")
    expect(Audit.run[:problems].join).to include("running balance", "pending balance")
    Payment.update_all(refunded_amount: 5)
    Operation.update_all(settled_at: Time.current)
    expect(Audit.run[:problems].join).to include("refunded amount", "the provider owes us")
  end
end
