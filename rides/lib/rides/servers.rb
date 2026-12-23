module Rides
  # A shard as a process: answers only once offers and trips are in its journal.
  class ShardServer
    attr_reader :port

    def initialize(name, dir, port:, sync: true)
      @lock_file = Rides.lock(dir)
      @journal = Journal::Disk.new(File.join(dir, "journal"), sync:)
      @dispatch = Dispatch.new(name, journal: @journal)
      @mutex = Mutex.new
      @service = Service.new(port) { |request| handle(request) }
      @port = @service.port
    end

    def close
      @service.close
      @journal.close
      @lock_file.close
    end

    private

    def handle(request)
      answer, written = @mutex.synchronize { [ @dispatch.handle(request), @journal.written ] }
      @journal.wait(written)
      answer
    end
  end

  # The wallet as a process. lose: the chance that it charges and then hangs up without
  # answering, to see the charge done again and not taken twice.
  class WalletServer
    attr_reader :port

    def initialize(dir, port:, sync: true, lose: 0.0)
      @lock_file = Rides.lock(dir)
      @journal = Journal::Disk.new(File.join(dir, "journal"), sync:)
      @wallet = Wallet.new(@journal)
      @lose = lose
      @mutex = Mutex.new
      @service = Service.new(port) { |request| handle(request) }
      @port = @service.port
    end

    def close
      @service.close
      @journal.close
      @lock_file.close
    end

    private

    def handle(request)
      answer, written = @mutex.synchronize { [ @wallet.handle(request), @journal.written ] }
      @journal.wait(written)
      request["api"] == "charge" && rand < @lose ? :hang_up : answer
    end
  end

  # The engine as a process. Workers ask for work and wait up to a second for some, so
  # they don't have to ask a hundred times a second.
  class EngineServer
    WAIT_FOR_WORK = 1.0
    TICK = 0.05

    attr_reader :port

    def initialize(dir, port:, sync: true)
      @lock_file = Rides.lock(dir)
      @journal = Journal::Disk.new(File.join(dir, "journal"), sync:)
      @engine = Engine.new(@journal)
      @mutex = Mutex.new
      @changed = ConditionVariable.new
      @service = Service.new(port) { |request| handle(request) }
      @port = @service.port
      @ticker = Thread.new { tick until @closed }
    end

    def close
      @closed = true
      @ticker.join
      @service.close
      @journal.close
      @lock_file.close
    end

    private

    def handle(request)
      waiting = %w[take_decision take_activity].include?(request["api"])
      give_up_at = Rides.now + WAIT_FOR_WORK
      answer, written = @mutex.synchronize do
        loop do
          answer = route(request)
          left = give_up_at - Rides.now
          break [ answer, @journal.written ] unless waiting && answer.empty? && left.positive?

          @changed.wait(@mutex, left)
        end
      end
      @changed.broadcast unless waiting
      # What the answer shows must survive a crash: a worker may act on it.
      @journal.wait(written)
      answer
    end

    def tick
      sleep TICK
      written = @mutex.synchronize do
        @engine.tick
        @journal.written
      end
      @changed.broadcast
      @journal.wait(written)
    end

    def route(request)
      id, token, worker = request.values_at("id", "token", "worker")
      case request["api"]
      when "start" then @engine.start(id, request["type"], request["input"])
      when "signal" then @engine.signal(id, request["name"], request["data"])
      when "take_decision" then @engine.take_decision(worker)
      when "decide"
        commands = request["commands"]
        raise Refused.new("bad_request", "commands are a list") unless commands.is_a?(Array) && commands.all?(Hash)

        @engine.decide(id, token, commands)
      when "fail_decision" then @engine.fail_decision(id, token, request["problem"])
      when "take_activity" then @engine.take_activity(worker)
      when "finish_activity"
        @engine.finish_activity(id, request["seq"], token, result: request["result"], error: request["error"])
      when "describe" then @engine.describe(id)
      when "overview" then @engine.overview
      when "flows" then { "flows" => @engine.flows }
      when "kill_worker" then @engine.kill_worker(worker)
      else raise Refused, "unknown_api"
      end
    end
  end

  # Runs workflow code and activities for the engine. Holds nothing that matters: kill
  # it any time, and another worker carries on from the history.
  class Worker
    def initialize(name, engine:, shards:, wallet:, deciders: 2, doers: 4, on_exit: -> { exit!(1) })
      @name = name
      @engine = engine
      @shards = shards
      @wallet = wallet
      @on_exit = on_exit
      @threads = Array.new(deciders) { Thread.new { decide } } + Array.new(doers) { Thread.new { act } }
    end

    def close
      @closed = true
      @threads.each(&:join)
    end

    private

    def decide
      engine = Line.new(*@engine, timeout: 3)
      until @closed
        work(engine) do
          decision = engine.call({ "api" => "take_decision", "worker" => @name })
          @on_exit.() if decision["exit"]
          next unless decision["id"]

          begin
            commands = Runner.decide(WORKFLOWS.fetch(decision["type"]), decision["id"], decision["input"], decision["history"])
            engine.call({ "api" => "decide", "id" => decision["id"], "token" => decision["token"], "commands" => commands })
          rescue NonDeterministic, KeyError => e
            engine.call({ "api" => "fail_decision", "id" => decision["id"], "token" => decision["token"], "problem" => e.message })
          end
        end
      end
    end

    def act
      engine = Line.new(*@engine, timeout: 3)
      lines = @shards.transform_values { |address| Line.new(*address) }
      wallet = Line.new(*@wallet)
      activities = Activities.new(shard: ->(name, request) { lines.fetch(name).call(request) }, wallet: ->(request) { wallet.call(request) })
      until @closed
        work(engine) do
          task = engine.call({ "api" => "take_activity", "worker" => @name })
          @on_exit.() if task["exit"]
          next unless task["id"]

          outcome = begin
            { "result" => activities.run(task["name"], task["args"]) }
          rescue StandardError => e
            { "error" => "#{e.class}: #{e.message}" }
          end
          engine.call({ "api" => "finish_activity", "id" => task["id"], "seq" => task["seq"], "token" => task["token"] }.merge(outcome))
        end
      end
    end

    def work(engine)
      yield
    rescue Refused
      nil # a lease that went to another worker: nothing to do
    rescue *Connection::FAILURES
      engine.close
      sleep 0.2 # the engine is down: try again soon
    end
  end

  # Pretend phones and riders against the real processes, in real time.
  class Phones
    STEP = 0.05

    attr_reader :city

    def initialize(engine:, shards:, seed: Random.new_seed, **options)
      @engine = Line.new(*engine, timeout: 0.5)
      @shards = shards.transform_values { |address| Line.new(*address, timeout: 0.3) }
      @breakers = shards.transform_values { Breaker.new }
      @city = City.new(
        random: Random.new(seed),
        ping: ->(name, request) { shard(name, request) },
        leave: ->(name, driver) { shard(name, { "api" => "leave", "driver" => driver }) },
        signal: ->(id, name, data) { @engine.call({ "api" => "signal", "id" => id, "name" => name, "data" => data }) },
        start: ->(id, input) { @engine.call({ "api" => "start", "id" => id, "type" => "trip", "input" => input }) },
        **options
      )
      @thread = Thread.new { run }
    end

    def stop_riders = @city.stop_riders

    def close
      @closed = true
      @thread.join
    end

    private

    def run
      last = Rides.now
      until @closed
        sleep STEP
        now = Rides.now
        @city.step(now, now - last)
        last = now
      end
    end

    def shard(name, request) = @breakers.fetch(name).call { @shards.fetch(name).call(request) }
  end
end
