require_relative "support/bank"

RSpec.describe Transactions::Coordinator do
  let(:bank) { Bank.new }

  def money(*accounts) = bank.balances.values_at(*accounts)

  describe "two-phase commit" do
    it "moves the money on both shards, once" do
      expect(bank.transfer("2pc", "A01", "A02", 250, id: "t1")).to eq({ "status" => "committed" })
      expect(bank.transfer("2pc", "A01", "A02", 250, id: "t1")).to eq({ "status" => "committed" }) # asked again
      expect(money("A01", "A02")).to eq([ 750, 1250 ])
      expect(bank.locks).to eq({})
    end

    it "moves nothing when a shard says no" do
      expect(bank.transfer("2pc", "A01", "A02", 1001)).to eq({ "status" => "aborted", "reason" => "A01 has too little" })
      expect(bank.transfer("2pc", "A01", "A27", 5)).to eq({ "status" => "aborted", "reason" => "A27 is closed" })
      bank.crash_shard(2)
      expect(bank.transfer("2pc", "A01", "A02", 5)).to eq({ "status" => "aborted", "reason" => "shard 2 doesn't answer" })
      bank.restart_shard(2)
      bank.coordinator.resend!
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 1000, 1000 ], {} ])
    end

    it "leaves the accounts locked while it is down after the votes, then aborts" do
      bank.crash_at = "after_votes"
      expect { bank.transfer("2pc", "A01", "A02", 100, id: "t1") }.to raise_error(Bank::Crash)
      bank.crash_coordinator
      expect(bank.locks.keys.sort).to eq(%w[A01 A02]) # in doubt: they promised, and nobody says what happened
      bank.crash_at = nil
      bank.recover
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 1000, 1000 ], {} ])
      expect(bank.transfer("2pc", "A01", "A02", 100, id: "t1")).to eq({ "status" => "committed" }) # the client asks again
      expect(money("A01", "A02")).to eq([ 900, 1100 ])
    end

    it "commits after a restart once the decision is on its disk" do
      bank.crash_at = "after_decision"
      expect { bank.transfer("2pc", "A01", "A02", 100, id: "t1") }.to raise_error(Bank::Crash)
      bank.crash_coordinator
      bank.crash_at = nil
      bank.recover
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 900, 1100 ], {} ])
      expect(bank.transfer("2pc", "A01", "A02", 100, id: "t1")).to eq({ "status" => "committed" })
      expect(money("A01", "A02")).to eq([ 900, 1100 ])
    end

    it "tells the second shard after a restart, when it died between the two" do
      bank.crash_at = "mid_commit"
      expect { bank.transfer("2pc", "A01", "A02", 100) }.to raise_error(Bank::Crash)
      bank.crash_coordinator
      expect([ money("A01", "A02"), bank.locks.keys ]).to eq([ [ 900, 1000 ], [ "A02" ] ])
      bank.crash_at = nil
      bank.boot
      bank.coordinator.resend!
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 900, 1100 ], {} ])
    end

    it "tells a shard that was away during phase two when it is back" do
      bank.on("after_decision") { bank.crash_shard(2) }
      expect(bank.transfer("2pc", "A01", "A02", 100)).to eq({ "status" => "committed" })
      bank.restart_shard(2)
      expect(bank.locks.keys).to eq([ "A02" ])
      bank.coordinator.resend! # without the shard asking
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 900, 1100 ], {} ])
    end

    it "aborts what a shard asked about while the votes came in" do
      bank.on("after_votes") { expect(bank.coordinator.status(bank.coordinator.overview["running"][0]["tx"])).to eq("abort") }
      expect(bank.transfer("2pc", "A01", "A02", 100)).to eq({ "status" => "aborted", "reason" => "a shard stopped waiting for the decision" })
      expect([ money("A01", "A02"), bank.locks ]).to eq([ [ 1000, 1000 ], {} ])
    end

    it "says wait while the decision is on its way to the disk" do
      seen = []
      log = bank.instance_variable_get(:@log)
      coordinator = bank.coordinator
      log.define_singleton_method(:wait) do |seq = nil|
        running = coordinator.overview["running"]
        seen << coordinator.status(running[0]["tx"]) if running.any?
        super(seq)
      end
      bank.transfer("2pc", "A01", "A02", 100)
      expect(seen).to eq([ "wait" ])
    end

    it "gives up an audit when a shard stopped waiting for it, instead of adding up two moments" do
      voted = Queue.new
      auditor = described_class.new(Transactions::Journal::Memory.new, 3, call: lambda do |shard, request|
        if request["api"] == "prepare" && shard == 2 # slow: the others have waited too long already
          2.times { voted.pop }
          bank.shards.first(2).each { |other| other.in_doubt(0).each { |tx| other.abort(tx) if auditor_says(tx) == "abort" } }
          bank.shards[2].step("t:credit", "A02", 100) # half of a transfer
        end
        bank.shards[shard].handle(request).tap { voted << shard if request["api"] == "prepare" }
      end)
      define_singleton_method(:auditor_says) { |tx| auditor.status(tx) }
      expect(auditor.audit(tries: 1)).to include("status" => "aborted")
    end

    it "tries an audit again, always as old as the first try" do
      ages = []
      shard = bank.shards[1]
      shard.prepare("young~1", [ [ "A01", -1 ] ], born: Time.now.to_f + 100)
      shard.define_singleton_method(:prepare) do |tx, ops, born: nil|
        ages << born
        super(tx, ops, born:)
      end
      bank.define_singleton_method(:pause) { } # nobody resolves the holder meanwhile
      expect(bank.coordinator.audit(tries: 3)).to eq({ "status" => "aborted", "reason" => "waited for a lock in vain" })
      expect([ ages.size, ages.uniq.size ]).to eq([ 3, 1 ])
    end

    it "reads every account at one moment" do
      bank.transfer("2pc", "A01", "A02", 100)
      audit = bank.coordinator.audit
      expect([ audit["status"], audit["sum"], audit["balances"].size, bank.locks ]).to eq([ "read", Transactions::TOTAL, 30, {} ])
      bank.crash_at = "after_votes"
      expect { bank.transfer("2pc", "A04", "A05", 1) }.to raise_error(Bank::Crash)
      bank.boot
      bank.define_singleton_method(:pause) { }
      expect(bank.coordinator.audit).to eq({ "status" => "aborted", "reason" => "A04 is held by another transaction" })
    end
  end

  describe "sagas" do
    it "takes, gives, and gives back when it can't give" do
      expect(bank.transfer("saga", "A01", "A02", 300, id: "s1")).to eq({ "status" => "done" })
      expect(bank.transfer("saga", "A01", "A02", 300, id: "s1")).to eq({ "status" => "done" })
      expect(bank.transfer("saga", "A01", "A27", 300)).to eq({ "status" => "compensated", "reason" => "A27 is closed" })
      expect(bank.transfer("saga", "A01", "A02", 5000)).to eq({ "status" => "failed", "reason" => "A01 has too little" })
      expect(money("A01", "A02", "A27")).to eq([ 700, 1300, 1000 ])
    end

    it "goes on after a crash between the steps" do
      bank.crash_at = "saga_after_debit"
      expect { bank.transfer("saga", "A01", "A02", 300, id: "s1") }.to raise_error(Bank::Crash)
      bank.crash_coordinator
      expect(bank.balances.values.sum).to eq(Transactions::TOTAL - 300) # the money is nowhere
      bank.crash_at = nil
      bank.recover
      expect(money("A01", "A02")).to eq([ 700, 1300 ])
      expect(bank.transfer("saga", "A01", "A02", 300, id: "s1")).to eq({ "status" => "done" })
    end

    it "waits for an account that a two-phase transaction holds, and for a shard that is down" do
      bank.crash_at = "after_votes"
      expect { bank.transfer("2pc", "A01", "A02", 1) }.to raise_error(Bank::Crash)
      bank.crash_at = nil
      bank.boot
      bank.crash_shard(2)
      waits = 0
      bank.define_singleton_method(:pause) do
        waits += 1
        restart_shard(2) if waits == 3
        resolve if waits == 5
      end
      expect(bank.transfer("saga", "A01", "A02", 10)).to eq({ "status" => "done" })
      expect(waits).to eq(5)
    end

    it "refuses nonsense" do
      [ { "id" => "x" }, { "id" => "a b", "mode" => "2pc", "from" => "A01", "to" => "A02", "amount" => 1 },
        { "id" => "x", "mode" => "3pc", "from" => "A01", "to" => "A02", "amount" => 1 }, { "id" => "x", "mode" => "2pc", "from" => "A01", "to" => "A01", "amount" => 1 },
        { "id" => "x", "mode" => "2pc", "from" => "A01", "to" => "A99", "amount" => 1 }, { "id" => "x", "mode" => "2pc", "from" => "A01", "to" => "A02", "amount" => 0 },
        { "id" => "x", "mode" => "2pc", "from" => "A01", "to" => "A02", "amount" => 2.5 }, { "id" => "audit-1", "mode" => "2pc", "from" => "A01", "to" => "A02", "amount" => 1 } ].each do |request|
        expect { bank.coordinator.transfer(request) }.to raise_error(Transactions::Refused, /a transfer is/), request.inspect
      end
    end
  end
end
