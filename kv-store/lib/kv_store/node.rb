module KvStore
  # One member of the cluster: its own disk, and its answers to the other nodes.
  # #receive is everything the others can ask for. None of it calls yet another
  # node, so nodes can never end up waiting for each other in a circle.
  class Node
    attr_reader :id, :config, :membership, :storage, :tree, :coordinator, :repair, :handoff, :transition
    attr_accessor :blocked # node ids we pretend not to reach, to try out broken networks

    def initialize(id:, dir:, address:, network:, config: Config.default, storage_options: {},
                   time: -> { Time.now.to_f }, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @id = id
      @network = network
      @address = address
      @config = config
      @time = time
      @blocked = []
      @storage = Storage.new(dir, **storage_options)
      @identity = Identity.new(File.join(dir, "identity.json"), id)
      @membership = Membership.new(id:, config:, path: File.join(dir, "members.json"), clock:)
      @lock = Mutex.new
      @tree = HashTree.new
      @storage.each { |storage_key, bytes| @tree.change(Position.key(storage_key), nil, Record.load(bytes)) }
      @coordinator = Coordinator.new(self)
      @repair = Repair.new(self)
      @handoff = Handoff.new(self)
      @transition = Transition.new(self, clock:)
      @membership.start_heartbeat((time.call * 1000).to_i) if @membership.known?
    end

    # --- Becoming part of a cluster ---

    # A new cluster: everyone starts with the same list, { id => address }.
    def found_cluster(addresses)
      addresses.each { |id, address| membership.add(id, address, "normal") }
      membership.start_heartbeat((@time.call * 1000).to_i)
    end

    # An existing cluster: ask any member.
    def join(address)
      membership.merge(@network.call(from: id, address:, op: "join", payload: { "id" => id, "address" => @address }))
      membership.start_heartbeat((@time.call * 1000).to_i)
    end

    def leave
      refuse_second_transition
      raise BadRequest, "#{config.n} nodes are the minimum" if membership.with_status("normal").size <= config.n

      membership.set_status(id, "leaving")
    end

    # For a node that is dead and won't come back. The others copy what it had.
    def remove(dead)
      raise BadRequest, "no such node" unless membership.status(dead)
      raise BadRequest, "#{dead} is alive: let it leave by itself" if membership.alive?(dead)

      membership.set_status(dead, "left")
    end

    # --- Talking to others ---

    def ask(peer, op, payload)
      return receive(id, op, payload) if peer == id
      raise Unreachable, "#{peer} is blocked" if blocked.include?(peer)

      @network.call(from: id, address: membership.address(peer), op:, payload:)
    rescue Unreachable
      membership.suspect(peer) unless peer == id
      raise
    end

    def receive(from, op, payload)
      raise Unreachable, "#{from} is blocked" if blocked.include?(from)

      case op
      when "read" then record(payload["key"]).to_h_list
      when "write" then write(payload).to_h_list
      when "replicate" then merge_all(payload["records"]) && true
      when "exchange" then exchange(payload["records"])
      when "roots" then payload["partitions"].map { |partition| tree.root(partition) }
      when "buckets" then payload["partitions"].map { |partition| tree.buckets(partition) }
      when "digests" then digests(payload["partition"], payload["bucket"])
      when "gossip"
        membership.merge(payload)
        membership.table
      when "join" then admit(payload)
      else raise BadRequest, "unknown operation"
      end
    rescue SSTable::Corrupt, SystemCallError, IOError => e
      warn "#{id}: disk problem: #{e.message}"
      raise Unreachable, "disk problem" # for the others it's the same: ask someone else
    end

    # One round of gossip: a node that seems alive, and one that doesn't. The second
    # one is how two halves find each other again after the network is repaired.
    def gossip
      membership.beat
      membership.others.partition { |peer| membership.available?(peer) }.filter_map(&:sample).each do |peer|
        membership.merge(ask(peer, "gossip", membership.table))
      rescue Unreachable
        next
      end
    end

    # --- What this node has ---

    def record(key)
      bytes = storage.get(Position.storage_key(key))
      bytes ? Record.load(bytes) : Record::EMPTY
    end

    def each_record(partition = nil, bucket = nil)
      return enum_for(:each_record, partition, bucket) unless block_given?

      from, to = partition && Position.range(partition, bucket)
      storage.each(from, to) { |storage_key, bytes| yield Position.key(storage_key), Record.load(bytes) }
    end

    def digests(partition, bucket) = each_record(partition, bucket).to_h { |key, record| [ key, record.digest ] }

    # Should this node have the partition, now or soon?
    def keeps?(partition, node_id = id)
      membership.owners(partition).include?(node_id) || membership.pending(partition).include?(node_id)
    end

    # Returns when everything is safely on the disk.
    def merge_all(records)
      records.each do |key, list|
        incoming = Record.from_h(list)
        change(key) do |mine|
          # An old "deleted" for a key that is gone here has done its job already.
          mine.empty? && incoming.forgettable?(forget_before) ? mine : mine.merge(incoming)
        end
      end
      storage.sync(storage.ticket)
    end

    # Drops keys that were handed over, unless they changed in the meantime.
    def forget(batch)
      @lock.synchronize do
        unchanged = batch.select { |key, record| self.record(key) == record }
        @identity.rename if unchanged.any? { |_, record| record.mentions?(@identity.actor) }
        unchanged.each { |key, record| save(key, record, nil) }
        unchanged.size
      end
    end

    # Forgets deleted keys after the grace period. Not earlier: a node that was down
    # meanwhile still has the old value and would bring it back.
    def purge
      each_record.sum do |key, record|
        next 0 unless record.forgettable?(forget_before)

        @lock.synchronize { self.record(key) == record && save(key, record, nil) ? 1 : 0 }
      end
    end

    def stats = storage.stats.merge("keys" => tree.keys)

    def close
      coordinator.finish_background
      storage.close
    end

    private

    # Saves a client's write and gives it its dot.
    def write(request)
      written = change(request["key"]) do |mine|
        dot = @identity.next_dot
        # It says "I've seen this write", but the write doesn't exist yet.
        raise BadRequest, "context is not valid" if request["context"].fetch(dot.first, 0) >= dot.last

        after = mine.write(dot:, at: now_ms, **request.slice("context", "value", "deleted").transform_keys(&:to_sym))
        if after.versions.size > config.max_siblings
          raise TooManySiblings, "#{config.max_siblings} versions already: read the key and send its context"
        end
        after
      end
      storage.sync(storage.ticket)
      written
    end

    def exchange(records)
      merge_all(records)
      records.keys.to_h { |key| [ key, record(key).to_h_list ] }
    end

    def admit(newcomer)
      new_id, address = newcomer.values_at("id", "address")
      status = membership.status(new_id)
      unless status == "joining" && membership.address(new_id) == address # asking twice is fine
        raise BadRequest, "there is already a node #{new_id}" unless [ nil, "left" ].include?(status)

        refuse_second_transition
        membership.add(new_id, address, "joining")
      end
      membership.table
    end

    # Two changes at once would need confirmations from both old and new owners of
    # both. One after the other is simple, and right.
    def refuse_second_transition
      busy = membership.with_status("joining", "leaving")
      raise BadRequest, "#{busy.first} is still #{membership.status(busy.first)}" if busy.any?
    end

    # Read, change, write as one step. Not synced yet when it returns.
    def change(key)
      @lock.synchronize do
        before = record(key)
        after = yield before
        save(key, before, after) unless after == before
        after
      end
    end

    def save(key, before, after)
      storage.put(Position.storage_key(key), after&.dump)
      tree.change(key, before.empty? ? nil : before, after)
      true
    end

    def now_ms = (@time.call * 1000).to_i
    def forget_before = now_ms - config.tombstone_grace * 1000
  end
end
