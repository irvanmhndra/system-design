module Rides
  # The workflow code doesn't do what its history says it did.
  class NonDeterministic < StandardError; end

  # An activity failed for good, after all its tries.
  class ActivityFailed < StandardError; end

  # What workflow code sees, as in Temporal or Cadence. The code is run from the start
  # every time something happens to its workflow. Each step it takes gets a number. A
  # step the history already has returns what happened then; the first step it doesn't
  # have becomes a command for the engine, and the code is stopped there.
  #
  # So the code must take the same steps every time: no clocks, no random numbers, no
  # talking to anybody except through activities. The history is the only memory.
  class Context
    attr_reader :id, :commands

    def initialize(id, history)
      @id = id
      @history = history
      @commands = []
      @seq = 0
      @steps = {} # seq => what the code asked for
      @ends = {} # seq => [what came of it, where in the history]
      @consumed = Set.new
      history.each_with_index do |event, i|
        case event["type"]
        when "activity_scheduled", "timer_started", "marker" then @steps[event["seq"]] = event
        when "activity_completed", "activity_failed", "timer_fired", "timer_cancelled" then @ends[event["seq"]] = [ event, i ]
        end
      end
    end

    # Have something done by a worker; its result once it is done. After some tries it
    # counts as failed. forever: for what must happen in the end, like taking the fare.
    def activity(name, *args, forever: false)
      args = JSON.parse(JSON.generate(args))
      seq = (@seq += 1)
      unless (asked = @steps[seq])
        @commands << { "do" => "activity", "seq" => seq, "name" => name, "args" => args }.merge(forever ? { "forever" => true } : {})
        suspend
      end
      expect(asked, seq, "activity_scheduled", name)
      done, = @ends[seq]
      suspend unless done
      raise ActivityFailed, "#{name}: #{done['error']}" if done["type"] == "activity_failed"

      done["result"]
    end

    def sleep(seconds) = wait_signal(nil, timeout: seconds)

    # The data of the first signal called name that nobody took yet, or nil once timeout
    # seconds have passed. Whichever of the two came first in the history wins, so the
    # answer is the same every time the code runs.
    def wait_signal(name, timeout:)
      seq = (@seq += 1)
      waiting = @steps[seq]
      signal = name && first_signal(name)
      unless waiting
        return take(signal) if signal # it was there before anybody waited for it

        @commands << { "do" => "timer", "seq" => seq, "seconds" => timeout, "name" => name.to_s }
        suspend
      end
      expect(waiting, seq, "timer_started", name.to_s)
      ended, at = @ends[seq]
      fired = ended && ended["type"] == "timer_fired" ? at : nil
      if signal && (fired.nil? || signal < fired)
        @commands << { "do" => "cancel_timer", "seq" => seq } unless ended
        return take(signal)
      end
      return if fired

      suspend
    end

    # For changing the code while workflows are running: a workflow that already got
    # past this point without the change keeps taking the old way (0).
    def version(change, newest)
      if (step = @steps[@seq + 1])
        return 0 unless step["type"] == "marker" && step["change"] == change

        @seq += 1
        return step["version"]
      end
      @seq += 1
      @commands << { "do" => "marker", "seq" => @seq, "change" => change, "version" => newest }
      newest
    end

    private

    def expect(step, seq, type, name)
      return if step["type"] == type && step.fetch("name", "").to_s == name

      raise NonDeterministic, "step #{seq} was #{step['type']} #{step['name']} when this workflow ran, and is now #{type} #{name}"
    end

    def first_signal(name)
      @history.each_index.find { |i| !@consumed.include?(i) && @history[i]["type"] == "signal" && @history[i]["name"] == name }
    end

    def take(i)
      @consumed << i
      @history[i]["data"]
    end

    def suspend = Fiber.yield(:suspended)
  end

  # Runs workflow code against a history and says what to do next.
  module Runner
    module_function

    def decide(code, id, input, history)
      context = Context.new(id, history)
      outcome = Fiber.new do
        [ :done, code.(context, input) ]
      rescue ActivityFailed => e
        [ :done, { "status" => "failed", "error" => e.message } ]
      end.resume
      context.commands << { "do" => "complete", "result" => outcome[1] } if outcome.is_a?(Array)
      context.commands
    end
  end
end
