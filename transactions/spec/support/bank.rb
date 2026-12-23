# Three shards and a coordinator in one process, talking through JSON as over the wire.
# Crashes are exceptions; a journal that crashes forgets what nobody waited for.
class Bank
  class Crash < StandardError; end

  attr_reader :shards, :journals, :coordinator, :down
  attr_accessor :time, :crash_at, :crash_chance, :lose_chance, :restart_chance

  def initialize(seed: 1)
    @random = Random.new(seed)
    @time = 0
    @journals = Array.new(3) { Transactions::Journal::Memory.new }
    @shards = Array.new(3) { |i| new_shard(i) }
    @down = Set.new
    @log = Transactions::Journal::Memory.new
    @crash_chance = @lose_chance = 0
    @restart_chance = 1
    @hooks = {}
    @lock = Mutex.new
    boot
  end

  def boot
    @coordinator = Transactions::Coordinator.new(@log, 3, call: ->(*args) { call(*args) }, failpoint: ->(name) { failpoint(name) }, pause: -> { pause })
  end
  def up? = !@coordinator.nil?
  def on(name, &block) = @hooks[name] = block

  def call(shard, request)
    raise Transactions::Unreachable if @lock.synchronize { @down.include?(shard) }

    answer = @shards[shard].handle(JSON.parse(JSON.generate(request)))
    answer = @shards[shard].refuse(request["tx"], "waited for a lock in vain") if answer["vote"] == "wait" # nothing to wait for here
    if @random.rand < @lose_chance # it did it, and died before its disk had it
      crash_shard(shard)
      raise Transactions::Unreachable
    end
    @journals[shard].wait
    JSON.parse(JSON.generate(answer))
  end

  def failpoint(name)
    @hooks.delete(name)&.call
    raise Crash, name if name == @crash_at || @random.rand < @crash_chance
  end

  # A saga waits for a shard that doesn't answer, or for an account that is held. Meanwhile
  # shards come back, and ask about what they promised.
  def pause
    @time += 1
    raise "a saga waits forever" if @time > 1_000_000

    @down.to_a.each { |i| restart_shard(i) if @random.rand < @restart_chance }
    resolve
  end

  def crash_shard(i)
    @lock.synchronize do
      @journals[i].crash!
      @down << i
    end
  end

  def restart_shard(i)
    @shards[i] = new_shard(i)
    @down.delete(i)
  end

  def crash_coordinator
    @log.crash!
    @coordinator = nil
  end

  # Back after a crash: tell again what was committed, go on with the sagas.
  def recover
    boot
    @coordinator.resend!
    @coordinator.unfinished_sagas.each { |id| @coordinator.resume(id) }
    resolve
  end

  # What shards do now and then: ask about what they promised long ago.
  def resolve
    @shards.each_with_index do |shard, i|
      next if @down.include?(i)

      shard.in_doubt(0).each do |tx|
        case @coordinator.status(tx)
        when "commit" then shard.commit(tx)
        when "abort" then shard.abort(tx)
        end
        @journals[i].wait
      end
    end
  end

  def transfer(mode, from, to, amount, id: "t-#{SecureRandom.hex(4)}")
    @coordinator.transfer({ "id" => id, "mode" => mode, "from" => from, "to" => to, "amount" => amount })
  end

  def balances = @shards.map(&:balances).reduce(:merge)
  def ledger = @shards.flat_map(&:ledger)
  def locks = @shards.map { |shard| shard.status["locks"] }.reduce(:merge)

  private

  def new_shard(i) = Transactions::Shard.new(i, 3, @journals[i], clock: -> { @time })
end
