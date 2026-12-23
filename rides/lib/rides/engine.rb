module Rides
  # The workflow service, like Temporal's server: it keeps every workflow's history,
  # hands work to workers, retries activities and fires timers. It never runs workflow
  # code. Workers ask it for work and may die at any moment; whatever they held is given
  # to another worker when its lease runs out.
  #
  # Every change is a journal record, applied the same way live and when the engine
  # starts again, so a timer set before a crash still fires after it.
  class Engine
    DECISION_LEASE = 2.0
    ACTIVITY_LEASE = 3.0
    MAX_ATTEMPTS = 12 # unless the workflow said forever
    RETRY_AFTER = 0.2 # doubled after every failed try, up to RETRY_AT_MOST
    RETRY_AT_MOST = 2.0
    RETRY_DECISION_AFTER = 2.0
    ID = /\A[\w-]{1,60}\z/

    def initialize(journal, clock: -> { Rides.clock })
      @journal = journal
      @clock = clock
      @flows = {}
      @needs = {} # workflows with something new to decide, oldest first
      @deciding = {} # id => lease
      @later = {} # id => when to try a failed decision again
      @problems = {} # id => why its last decision failed
      @activities = {} # [id, seq] => task
      @timers = {} # [id, seq] => when it fires
      @workers = {}
      @tokens = 0
      @expired = { "decisions" => 0, "activities" => 0 } # leases whose worker died or froze
      # Replaying puts every open workflow up for a decision again (its "started" does),
      # so whatever was being decided when the engine stopped is decided again. A
      # decision with nothing new simply takes no step.
      journal.records.each { |record| apply(record) }
    end

    def written = @journal.written

    def start(id, type, input)
      raise Refused.new("bad_request", "an id is 1 to 60 letters, digits, - or _") unless id.is_a?(String) && id.match?(ID)
      raise Refused.new("bad_request", "a workflow needs a type and a JSON object") unless type.is_a?(String) && input.is_a?(Hash)
      return { "id" => id, "new" => false } if @flows.key?(id)

      write("r" => "start", "id" => id, "type" => type, "input" => input, "at" => @clock.())
      { "id" => id, "new" => true }
    end

    def signal(id, name, data)
      flow = @flows[id] or raise Refused.new("unknown", "there is no workflow #{id}")
      raise Refused.new("closed", "#{id} has ended") if flow["closed"]
      raise Refused.new("bad_request", "a signal has a name") unless name.is_a?(String) && name.size <= 100

      event(id, "type" => "signal", "name" => name, "data" => data)
      {}
    end

    # The oldest workflow with something new, with its whole history, for one worker.
    def take_decision(worker)
      return exit_for(worker) if seen(worker)["exit"]

      now = @clock.()
      id = @needs.each_key.find { |candidate| (lease = @deciding[candidate]).nil? || lease["until"] < now } or return {}
      @needs.delete(id)
      flow = @flows[id]
      lease = @deciding[id] = { "token" => (@tokens += 1), "until" => now + DECISION_LEASE, "worker" => worker }
      { "id" => id, "token" => lease["token"], "type" => flow["type"], "input" => flow["input"], "history" => flow["history"] }
    end

    # What the worker's run of the code asked for. A lease that went to another worker
    # in the meantime makes this worthless.
    def decide(id, token, commands)
      lease = @deciding[id]
      raise Refused.new("stale", "this decision went to another worker") unless lease && lease["token"] == token

      @deciding.delete(id)
      @problems.delete(id)
      flow = @flows[id]
      seen(lease["worker"])["decisions"] += 1
      commands.each do |command|
        break if flow["closed"]

        seq = command["seq"]
        case command["do"]
        when "activity"
          event(id, "type" => "activity_scheduled", "seq" => seq, "name" => command["name"], "args" => command["args"], "forever" => command["forever"] == true) unless flow["steps"][seq]
        when "timer"
          event(id, "type" => "timer_started", "seq" => seq, "name" => command["name"], "fire_at" => @clock.() + command["seconds"]) unless flow["steps"][seq]
        when "cancel_timer"
          event(id, "type" => "timer_cancelled", "seq" => seq) if @timers.key?([ id, seq ])
        when "marker"
          event(id, "type" => "marker", "seq" => seq, "change" => command["change"], "version" => command["version"]) unless flow["steps"][seq]
        when "complete"
          event(id, "type" => "completed", "result" => command["result"])
        else raise Refused.new("bad_request", "no command #{command['do'].inspect}")
        end
      end
      {}
    end

    # The code couldn't run, say because it no longer matches its history. Tried again
    # later, forever, as Temporal does: maybe a fixed version gets deployed.
    def fail_decision(id, token, problem)
      lease = @deciding[id]
      raise Refused.new("stale", "this decision went to another worker") unless lease && lease["token"] == token

      @deciding.delete(id)
      @problems[id] = problem.to_s[0, 300]
      @later[id] = @clock.() + RETRY_DECISION_AFTER
      {}
    end

    def take_activity(worker)
      return exit_for(worker) if seen(worker)["exit"]

      now = @clock.()
      key, task = @activities.find { |_, candidate| candidate["ready_at"] <= now && candidate["lease"].nil? }
      return {} unless key

      task["attempt"] += 1
      task["lease"] = { "token" => (@tokens += 1), "until" => now + ACTIVITY_LEASE, "worker" => worker }
      { "id" => key[0], "seq" => key[1], "name" => task["name"], "args" => task["args"], "attempt" => task["attempt"], "token" => task["lease"]["token"] }
    end

    # An answer after the lease ran out is turned away: by then the activity may be
    # running again elsewhere. Activities happen at least once, never exactly once.
    def finish_activity(id, seq, token, result: nil, error: nil)
      task = @activities[[ id, seq ]]
      raise Refused.new("stale", "this activity went to another worker") unless task && task.dig("lease", "token") == token

      seen(task["lease"]["worker"])["activities"] += 1
      if error
        failure([ id, seq ], error.to_s[0, 300])
      else
        event(id, "type" => "activity_completed", "seq" => seq, "result" => result)
      end
      {}
    end

    # Run often: leases that ran out, decisions to try again, timers that are due.
    def tick
      now = @clock.()
      @deciding.select { |_, lease| lease["until"] < now }.each_key do |id|
        @deciding.delete(id)
        @expired["decisions"] += 1
        @needs[id] = true unless @flows[id]["closed"]
      end
      @later.select { |_, at| at <= now }.each_key do |id|
        @later.delete(id)
        @needs[id] = true unless @flows[id]["closed"]
      end
      @activities.select { |_, task| task["lease"] && task["lease"]["until"] < now }.each_key do |key|
        @expired["activities"] += 1
        failure(key, "no answer within #{ACTIVITY_LEASE} s")
      end
      @timers.select { |_, at| at <= now }.each_key { |id, seq| event(id, "type" => "timer_fired", "seq" => seq) }
    end

    def kill_worker(name)
      raise Refused.new("unknown", "no worker #{name}") unless @workers.key?(name)

      @workers[name]["exit"] = true
      {}
    end

    def describe(id)
      flow = @flows[id] or raise Refused.new("unknown", "there is no workflow #{id}")
      summary(flow).merge("history" => flow["history"])
    end

    def overview
      now = @clock.()
      flows = @flows.values
      open, closed = flows.partition { |flow| !flow["closed"] }
      {
        "open" => open.size,
        "results" => closed.map { |flow| flow["result"].is_a?(Hash) && flow["result"]["status"] || "done" }.tally,
        "expired" => @expired,
        "activities" => { "waiting" => @activities.count { |_, task| task["lease"].nil? }, "running" => @activities.count { |_, task| task["lease"] } },
        "timers" => @timers.size,
        "workers" => @workers.map { |name, worker| { "name" => name, "alive" => now - worker["seen"] < 2.5, "decisions" => worker["decisions"], "activities" => worker["activities"] } },
        "flows" => (open.last(12) + closed.last(12)).sort_by { |flow| -flow["started_at"] }.map { |flow| summary(flow) }
      }
    end

    def flows = @flows.values.map { |flow| summary(flow) }

    private

    def summary(flow)
      last = flow["history"].last
      {
        "id" => flow["id"], "input" => flow["input"], "closed" => flow["closed"], "result" => flow["result"],
        "events" => flow["history"].size, "last" => last && last["type"], "started_at" => flow["started_at"],
        "problem" => @problems[flow["id"]]
      }
    end

    def seen(worker)
      raise Refused.new("bad_request", "a worker has a name") unless worker.is_a?(String) && worker.match?(ID)

      (@workers[worker] ||= { "decisions" => 0, "activities" => 0 })["seen"] = @clock.()
      @workers[worker]
    end

    def exit_for(worker)
      @workers.delete(worker)
      { "exit" => true }
    end

    def failure(key, error)
      task = @activities[key]
      task["lease"] = nil
      task["error"] = error
      if task["attempt"] >= MAX_ATTEMPTS && !task["forever"]
        event(key[0], "type" => "activity_failed", "seq" => key[1], "error" => error)
      else
        task["ready_at"] = @clock.() + [ RETRY_AFTER * 2**(task["attempt"] - 1), RETRY_AT_MOST ].min
      end
    end

    def event(id, event) = write("r" => "event", "id" => id, "event" => event.merge("at" => @clock.()))

    def write(record)
      @journal.append(record)
      apply(record)
    end

    def apply(record)
      if record["r"] == "start"
        @flows[record["id"]] = {
          "id" => record["id"], "type" => record["type"], "input" => record["input"], "started_at" => record["at"],
          "history" => [], "steps" => {}, "closed" => false, "result" => nil
        }
        record = { "id" => record["id"], "event" => { "type" => "started", "at" => record["at"] } }
      end
      id = record["id"]
      flow = @flows.fetch(id)
      event = record["event"]
      flow["history"] << event
      seq = event["seq"]
      case event["type"]
      when "started", "signal" then @needs[id] = true
      when "activity_scheduled"
        flow["steps"][seq] = event
        @activities[[ id, seq ]] = { "name" => event["name"], "args" => event["args"], "forever" => event["forever"], "attempt" => 0, "ready_at" => 0, "lease" => nil }
      when "timer_started"
        flow["steps"][seq] = event
        @timers[[ id, seq ]] = event["fire_at"]
      when "marker" then flow["steps"][seq] = event
      when "activity_completed", "activity_failed"
        @activities.delete([ id, seq ])
        @needs[id] = true
      when "timer_fired"
        @timers.delete([ id, seq ])
        @needs[id] = true
      when "timer_cancelled" then @timers.delete([ id, seq ])
      when "completed"
        flow["closed"] = true
        flow["result"] = event["result"]
        @needs.delete(id)
        @later.delete(id)
        @activities.delete_if { |(flow_id, _), _| flow_id == id }
        @timers.delete_if { |(flow_id, _), _| flow_id == id }
      end
    end
  end
end
