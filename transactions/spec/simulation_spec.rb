require_relative "support/bank"

# Hundreds of transfers while the coordinator dies at every dangerous moment and shards
# die before their disk had what they did. Then the books must add up.
RSpec.describe "The bank, simulated" do
  def run(seed, modes)
    random = Random.new(seed)
    bank = Bank.new(seed:)
    bank.crash_chance = 0.04
    bank.lose_chance = 0.02
    bank.restart_chance = 0.3
    transfers = {}
    unknown = []
    count = Hash.new(0)
    audits = []
    600.times do |n|
      unless bank.up?
        next unless random.rand < 0.3

        begin
          bank.recover
        rescue Bank::Crash # again, while going on with a saga
          bank.crash_coordinator
          next
        end
        count[:recoveries] += 1
        # Some clients ask again, with the same id.
        unknown.select! do |id|
          next true unless bank.up? && random.rand < 0.5

          transfer = transfers[id]
          transfer[:said] = bank.transfer(transfer[:mode], transfer[:from], transfer[:to], transfer[:amount], id:)["status"]
          false
        rescue Bank::Crash
          bank.crash_coordinator
          true
        end
        next unless bank.up?
      end
      bank.down.to_a.each { |i| bank.restart_shard(i) if random.rand < 0.2 }
      bank.crash_shard(random.rand(3)) if random.rand < 0.01
      from, to = Transactions::ACCOUNTS.sample(2, random:)
      id = "t#{n}"
      transfers[id] = { mode: modes.sample(random:), from:, to:, amount: random.rand(1..400), said: "unknown" }
      begin
        transfers[id][:said] = bank.transfer(transfers[id][:mode], from, to, transfers[id][:amount], id:)["status"]
        bank.resolve
        audits << bank.coordinator.audit if random.rand < 0.1
      rescue Bank::Crash
        bank.crash_coordinator
        unknown << id
        count[:crashes] += 1
      end
    end
    bank.down.to_a.each { |i| bank.restart_shard(i) }
    bank.crash_chance = bank.lose_chance = 0
    bank.recover
    [ bank, transfers, count, audits ]
  end

  [ %w[2pc], %w[saga], %w[2pc saga] ].each do |modes|
    3.times do |i|
      it "keeps the books with #{modes.join(' and ')}, run #{i + 1}" do
        seed = RSpec.configuration.seed * 10 + i
        bank, transfers, count, audits = run(seed, modes)
        expect(Transactions::Books.problems(transfers, bank.ledger, bank.balances)).to eq([]), "seed #{seed}"
        expect([ bank.locks, bank.coordinator.overview.values_at("running", "sagas", "pending") ]).to eq([ {}, [ [], [], [] ] ])
        said = transfers.values.map { |transfer| transfer[:said] }.tally
        expect(said.values_at("committed", "done").compact.sum).to be > 150
        expect(count[:crashes]).to be > 5
        expect(count[:recoveries]).to be > 5
        read = audits.select { |audit| audit["status"] == "read" }
        expect(read.size).to be > 5
        # A consistent read sees all the money, unless a saga is half way.
        expect(read.map { |audit| audit["sum"] }.uniq).to eq([ Transactions::TOTAL ]) if modes == %w[2pc]
      end
    end
  end
end
