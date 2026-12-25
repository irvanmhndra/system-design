module Metrics
  # Rules like: errors per second > 5, for 60 seconds. For each series that a rule finds:
  #
  #   (nothing) -> pending -> firing -> (nothing), and "resolved" is sent
  #
  # `for` is what keeps people asleep: one bad scrape isn't a problem.
  class Alerts
    Rule = Data.define(:name, :query, :above, :below, :for, :absent) do
      # absent: fire when the query finds nothing. A rule on a series that is gone is
      # silent forever otherwise, and silence looks like health.
      def initialize(name:, query:, above: nil, below: nil, for: 0, absent: false)
        super(name:, query:, above:, below:, for: binding.local_variable_get(:for), absent:)
      end

      def found(store, now)
        values = query.at(store, now)
        return values.empty? ? { {} => 0.0 } : {} if absent

        values.select { |_, value| above && value > above || below && value < below }
      end
    end

    # path: where the state survives a restart. notify: gets a hash. It may get the same
    # one twice, `key` says so.
    def initialize(store, rules, path:, notify:, repeat: 4 * 3600)
      @store, @rules, @path, @notify, @repeat = store, rules, path, notify, repeat * 1000
      @states = File.exist?(path) ? JSON.parse(File.read(path)).to_h : {}
      @lock = Mutex.new
    end

    def active = @lock.synchronize { @states.map { |(name, labels), state| { name:, labels:, state: state["sent"] ? "firing" : "pending", since: state["since"], value: state["value"] } } }

    def evaluate(now)
      @lock.synchronize do
        before = @states
        @states = @rules.flat_map { |rule| rule.found(@store, now).map { |labels, value| check(rule, labels, value, now, before) } }.to_h
        (before.keys - @states.keys).each do |key|
          state = before[key]
          # It stays firing until somebody has heard that it is over.
          @states[key] = state if state["sent"] && !send(key, state, "resolved", now)
        end
        Files.write(@path, JSON.generate(@states.to_a)) if @states != before
      end
    end

    private

    def check(rule, labels, value, now, before)
      key = [ rule.name, labels ]
      state = { "since" => now }.merge(before[key] || {}).merge("value" => value)
      due = now - state["since"] >= rule.for * 1000 && (state["sent"].nil? || now - state["sent"] >= @repeat)
      state = state.merge("sent" => now) if due && send(key, state, "firing", now)
      [ key, state ]
    end

    # "sent" is remembered after sending. Dying in between sends it twice, which is better
    # than never.
    def send((name, labels), state, status, now)
      @notify.call(key: "#{name}/#{labels.sort.map { it.join("=") }.join(",")}/#{state["since"]}", name:, labels:, status:, value: state["value"], since: state["since"], at: now)
      true
    rescue StandardError => error
      warn "couldn't send #{name}: #{error.message}"
      false
    end
  end
end
