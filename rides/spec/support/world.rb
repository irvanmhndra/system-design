# Everything in one process, with a pretend clock, so a test can run minutes of rides
# in a second and crash anything at any moment:
#
# - the engine, losing what it hadn't synced, and starting again from its journal;
# - workers, dying after taking a decision or an activity, or after doing an activity
#   but before saying so;
# - shards, forgetting where every driver is and what they hadn't synced;
# - the wallet, charging but losing the answer.
#
# Every message goes through JSON, as on the network.
class World
  class Lost < StandardError; end

  attr_reader :engine, :city, :wallet, :journal, :crashes, :code
  attr_accessor :time

  def initialize(seed:, chaos: {}, code: Rides::WORKFLOWS, **city)
    @random = Random.new(seed)
    @chaos = chaos
    @code = code
    @time = 1_000_000.0
    @clock = -> { @time }
    @journal = Rides::Journal::Memory.new
    @engine = Rides::Engine.new(@journal, clock: @clock)
    @shard_journals = Rides::SHARDS.to_h { |name| [ name, Rides::Journal::Memory.new ] }
    @shards = Rides::SHARDS.to_h { |name| [ name, Rides::Dispatch.new(name, journal: @shard_journals[name], clock: @clock) ] }
    @wallet = Rides::Wallet.new(Rides::Journal::Memory.new)
    @crashes = Hash.new(0)
    @activities = Rides::Activities.new(shard: ->(name, request) { shard(name, request) }, wallet: ->(request) { wallet_call(request) })
    @city = Rides::City.new(
      random: @random,
      ping: ->(name, request) { shard(name, request) },
      leave: ->(name, driver) { shard(name, { "api" => "leave", "driver" => driver }) },
      signal: ->(id, name, data) { call(:signal, id, name, data) },
      start: ->(id, input) { call(:start, id, "trip", input) },
      **city
    )
  end

  def chance?(name) = @random.rand < @chaos.fetch(name, 0)

  # The engine as the server runs it: an answer only once the journal has it, and a
  # crash may come in between.
  def call(method, *args, **options)
    raise Lost if chance?(:engine_unreachable)

    answer = round_trip(@engine.public_send(method, *round_trip(args), **options))
    if chance?(:engine_crash)
      crash_engine
      raise Lost
    end
    @journal.wait
    answer
  end

  def crash_engine
    @crashes[:engine] += 1
    @journal.crash!
    @engine = Rides::Engine.new(@journal, clock: @clock)
  end

  # As the server runs it: an answer only once its journal has it.
  def shard(name, request)
    raise Lost if chance?(:shard_unreachable)

    answer = round_trip(@shards.fetch(name).handle(round_trip(request)))
    if chance?(:shard_restart)
      @crashes[:shard] += 1
      @shard_journals[name].crash!
      @shards[name] = Rides::Dispatch.new(name, journal: @shard_journals[name], clock: @clock)
      raise Lost
    end
    @shard_journals[name].wait
    answer
  end

  def wallet_call(request)
    answer = round_trip(@wallet.handle(round_trip(request)))
    raise Lost if chance?(:wallet_lost)

    answer
  end

  # One worker's turn: a decision and an activity, if there are any.
  def work(worker)
    decision = call(:take_decision, worker)
    if decision["id"]
      return @crashes[:worker] += 1 if chance?(:worker_dies)

      begin
        commands = Rides::Runner.decide(@code.fetch(decision["type"]), decision["id"], decision["input"], decision["history"])
        call(:decide, decision["id"], decision["token"], commands)
      rescue Rides::NonDeterministic => e
        call(:fail_decision, decision["id"], decision["token"], e.message)
      end
    end
    task = call(:take_activity, worker)
    return unless task["id"]
    return @crashes[:worker] += 1 if chance?(:worker_dies)

    outcome = begin
      { result: @activities.run(task["name"], task["args"]) }
    rescue StandardError => e
      { error: e.message }
    end
    return @crashes[:worker] += 1 if chance?(:worker_dies)

    call(:finish_activity, task["id"], task["seq"], task["token"], **outcome)
  rescue Lost, Rides::Refused
    nil
  end

  def step(dt = 0.1, workers: 3)
    @time += dt
    begin
      call(:tick)
    rescue Lost
      nil
    end
    @city.step(@time, dt)
    workers.times { |i| 3.times { work("w#{i}") } }
  end

  def run(seconds, dt = 0.1, **options)
    (seconds / dt).round.times { step(dt, **options) }
  end

  # Riders stop asking; everything going on may finish.
  def drain(at_most: 300)
    @city.stop_riders
    @chaos = {}
    run(1) until @engine.overview["open"].zero? && @city.busy.zero? || (at_most -= 1).negative?
  end

  def flows = @engine.flows

  def round_trip(value) = JSON.parse(JSON.generate(value))
end
