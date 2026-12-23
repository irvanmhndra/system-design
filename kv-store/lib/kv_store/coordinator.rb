module KvStore
  # Handles a read or write from a client. Any node can do this for any key: it
  # knows from the ring whom to ask.
  #
  # With N copies, a write that waits for W and a read that waits for R meet in at
  # least one node when R + W > N. So the read sees the write.
  #
  # `strict` decides what happens when owners are down:
  # - false: the next nodes on the ring step in ("sloppy quorum"). Nearly every
  #   write works, but a read may ask other nodes than the write did.
  # - true: only the real owners count. If too few answer, the request fails.
  class Coordinator
    def initialize(node)
      @node = node
      @background = []
      @lock = Mutex.new
    end

    def read(key, r: config.r, strict: false)
      partition = Position.partition(key)
      targets, spares = choose(partition, r, strict)
      answers, others = ask_all(targets, spares, r) { |id| @node.ask(id, "read", "key" => key) }
      raise NotEnoughReplicas, "#{answers.size} of #{r} nodes answered" if answers.size < r

      in_background { repair(key, partition, answers + others.call) }
      merged(answers)
    end

    # `context` comes from the client's last read: the versions it is replacing.
    def write(key, value: nil, deleted: false, context: {}, w: config.w, strict: false)
      partition = Position.partition(key)
      targets, spares = choose(partition, w, strict)
      pending = @node.membership.pending(partition)
      request = { "key" => key, "value" => value, "deleted" => deleted, "context" => context }

      # One node gives the write its dot and saves it. The others get the result.
      # Only a node that keeps this key may do that, hence not always this one.
      nodes = targets + spares
      nodes = [ @node.id ] + (nodes - [ @node.id ]) if targets.include?(@node.id)
      first, record = first_answer(nodes) { |id| @node.ask(id, "write", request) }
      raise NotEnoughReplicas, "no node could save it" unless first

      rest = (strict ? targets : by_availability(nodes)) - [ first ] - pending
      copies = strict ? rest.size : config.n - 1
      # While a node joins or leaves, W real owners aren't enough: one of them may
      # be on its way out. One more confirmation for each newcomer makes up for it.
      needed = w - 1 + pending.size
      payload = { "records" => { key => record } }
      answers, = ask_all(rest.first(copies) + (pending - [ first ]), strict ? [] : rest.drop(copies), needed) do |id|
        @node.ask(id, "replicate", payload)
      end
      # Not undone: the copies that exist stay. "Failed" means "not sure".
      raise NotEnoughReplicas, "#{answers.size + 1} of #{needed + 1} nodes saved it" if answers.size < needed

      Record.from_h(record)
    end

    # Waits for read repairs. For tests and for a clean shutdown.
    def finish_background
      while (thread = @lock.synchronize { @background.shift })
        thread.join
      end
    end

    private

    def config = @node.config

    def choose(partition, needed, strict)
      members = @node.membership
      return [ by_availability(members.walk(partition)).first(config.n), by_availability(members.walk(partition)).drop(config.n) ] unless strict

      owners = members.owners(partition)
      alive = owners.count { |id| members.alive?(id) }
      # Refuse before writing anything, instead of writing it and then saying "failed".
      raise NotEnoughReplicas, "#{alive} of #{needed} owners are alive" if alive < needed

      [ owners, [] ]
    end

    def by_availability(nodes) = nodes.partition { |id| @node.membership.available?(id) }.flatten

    def first_answer(nodes)
      nodes.each do |id|
        return [ id, yield(id) ]
      rescue Unreachable
        next
      end
      nil
    end

    # Asks all targets at once and returns as soon as `needed` have answered. If one
    # fails, a spare takes its place. The second result waits for the stragglers.
    def ask_all(targets, spares, needed)
      spares = Queue.new(spares)
      results = Queue.new
      targets.each do |id|
        Thread.new do
          begin
            results << [ id, yield(id) ]
          rescue Unreachable
            id = begin
              spares.pop(true)
            rescue ThreadError
              nil
            end
            id ? retry : results << nil
          rescue => e
            warn "#{@node.id}: #{id} answered with #{e.class}: #{e.message}"
            results << nil
          end
        end
      end

      waiting = targets.size
      answers = []
      take = lambda do
        answer = results.pop
        waiting -= 1
        answers << answer if answer
      end
      take.call while answers.size < needed && waiting > 0
      enough = answers.dup
      [ enough, -> { take.call while waiting > 0; answers - enough } ]
    end

    def merged(answers) = answers.map { |_, list| Record.from_h(list) }.reduce(Record::EMPTY, :merge)

    # Read repair: whoever answered with something old gets the current state.
    def repair(key, partition, answers)
      current = merged(answers)
      owners = @node.membership.owners(partition)
      answers.each do |id, list|
        next if Record.from_h(list) == current || !owners.include?(id)

        @node.ask(id, "replicate", "records" => { key => current.to_h_list })
      rescue Unreachable
        next # the periodic comparison will find it
      end
    end

    def in_background(&)
      @lock.synchronize do
        @background.select!(&:alive?)
        @background << Thread.new(&)
      end
    end
  end
end
