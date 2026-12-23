module Raft
  # Did a key behave like one register, changed by one operation at a time, each at
  # some moment between when it was asked and when it answered? It tries orders and
  # goes back when one doesn't fit (Wing and Gong, with Lowe's memory of what was tried).
  #
  # An operation without an answer (ret nil) may have happened at any time after it was
  # asked, or never.
  module Checker
    # kind: :write, :read, :cas. For a read, result is what it saw. For a cas, result
    # is true or false, and seen what it found when false.
    Op = Struct.new(:kind, :value, :expect, :result, :call, :ret, :seen)

    class TooHard < StandardError; end

    module_function

    def linearizable?(ops, initial: nil, budget: 2_000_000)
      events = []
      ops.each_with_index do |op, i|
        events << [ op.call, 0, i ]
        events << [ op.ret, 1, i ] if op.ret
      end
      events.sort_by! { |time, kind, i| [ time, kind, i ] } # asked before answered, when at the same time
      count = events.size
      head = count
      after = Array.new(count + 1) { |k| k + 1 < count + 1 && k < count ? k + 1 : nil }
      before = Array.new(count + 1) { |k| k.zero? ? head : k - 1 }
      after[head] = count.zero? ? nil : 0
      after[count - 1] = nil if count.positive?
      call_of = {}
      return_of = {}
      events.each_with_index { |(_, kind, i), k| kind.zero? ? call_of[i] = k : return_of[i] = k }

      take = lambda do |k|
        after[before[k]] = after[k]
        before[after[k]] = before[k] if after[k]
      end
      put = lambda do |k|
        after[before[k]] = k
        before[after[k]] = k if after[k]
      end

      state = initial
      done = 0
      stack = []
      tried = Set.new
      open = return_of.size
      entry = after[head]
      steps = 0
      while open.positive?
        raise TooHard, "more than #{budget} steps" if (steps += 1) > budget

        if entry && events[entry][1].zero?
          i = events[entry][2]
          fits, changed = apply(state, ops[i])
          if fits && tried.add?([ done | (1 << i), changed ])
            stack << [ i, state ]
            state = changed
            done |= 1 << i
            take.(call_of[i])
            take.(return_of[i]) if return_of[i]
            open -= 1 if return_of[i]
            entry = after[head]
          else
            entry = after[entry]
          end
        else
          # An answer, and what it answered isn't in the order yet: go back.
          return false if stack.empty?

          i, state = stack.pop
          done &= ~(1 << i)
          put.(return_of[i]) if return_of[i]
          put.(call_of[i])
          open += 1 if return_of[i]
          entry = after[call_of[i]]
        end
      end
      true
    end

    def apply(state, op)
      case op.kind
      when :write then [ true, op.value ]
      when :read then [ state == op.result, state ]
      when :cas
        if op.ret.nil? || op.result
          state == op.expect ? [ true, op.value ] : [ false, state ]
        else
          [ state != op.expect && state == op.seen, state ]
        end
      end
    end
  end
end
