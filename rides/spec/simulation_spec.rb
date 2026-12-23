require_relative "support/world"

# Minutes of rides in three cities while everything breaks, then the books: every ride
# driven by the driver its workflow names, no driver on two at once, every completed
# trip charged once and nothing else charged.
RSpec.describe "Rides under failures" do
  CHAOS = {
    "nothing breaks" => {},
    "workers die" => { worker_dies: 0.05 },
    "the engine crashes" => { engine_crash: 0.003, engine_unreachable: 0.02 },
    "shards restart" => { shard_restart: 0.002, shard_unreachable: 0.02 },
    "everything at once" => { worker_dies: 0.05, engine_crash: 0.002, engine_unreachable: 0.02, shard_restart: 0.001, shard_unreachable: 0.02, wallet_lost: 0.3 }
  }.freeze

  CHAOS.each do |name, chaos|
    [ 1, 2 ].each do |seed|
      it "adds up when #{name} (seed #{seed})" do
        world = World.new(seed:, chaos:, drivers: 25, riders: 1.5)
        world.run(90)
        world.drain
        flows = world.flows
        results = flows.map { |flow| flow.dig("result", "status") }.tally

        expect(Rides::Check.problems(flows, world.city.rides, world.wallet.charges)).to eq([])
        expect(results.fetch("completed", 0)).to be > flows.size * 0.6
        expect(world.city.crossings).to be > 0
        expect(world.crashes.values.sum).to be > 0 unless chaos.empty?
        # Nothing broke, so no ride may be lost: not even when its driver crossed a line.
        expect(results).not_to have_key("driver_lost") if chaos.empty?
      end
    end
  end

  it "charges every ride, however long the wallet is away" do
    world = World.new(seed: 1, chaos: { wallet_lost: 1 }, drivers: 25, riders: 1.5)
    world.run(120)
    world.drain
    expect(world.flows.map { |flow| flow.dig("result", "status") }).not_to include("failed")
    expect(Rides::Check.problems(world.flows, world.city.rides, world.wallet.charges)).to eq([])
  end
end
