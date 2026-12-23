module KvStore
  # Who belongs to the cluster, and who seems to be alive. There is no central
  # list: once in a while every node swaps its table with a random other one. News
  # reaches everyone in a few rounds, like gossip.
  #
  # Two separate questions, on purpose:
  # - Status (joining, normal, leaving, left) decides who owns which keys. It only
  #   changes when an operator says so.
  # - Alive or not decides whom to ask right now. A node that restarts for a minute
  #   must not cause terabytes to move.
  class Membership
    Member = Struct.new(:address, :status, :version, :heartbeat) do
      def to_h_plain = { "address" => address, "status" => status, "version" => version, "heartbeat" => heartbeat }
    end

    ORDER = %w[joining normal leaving left].freeze

    attr_reader :id

    # `clock` only measures how much time passed (it's monotonic).
    def initialize(id:, config:, path:, clock:)
      @id = id
      @config = config
      @path = path
      @clock = clock
      @lock = Monitor.new
      @members = {}
      @heard = {}     # when each heartbeat last went up, by our own clock
      @suspected = {} # who didn't answer us just now
      load
    end

    def known? = @lock.synchronize { @members.key?(id) }

    def add(id, address, status)
      @lock.synchronize do
        @members[id] = Member.new(address, status, (@members[id]&.version || 0) + 1, @members[id]&.heartbeat || [ 0, 0 ])
        @heard[id] = @clock.call
        changed
      end
    end

    def set_status(id, status)
      @lock.synchronize { add(id, @members.fetch(id).address, status) if @members.fetch(id).status != status }
    end

    # A restart begins a new generation, so counting from 0 again isn't "older".
    def start_heartbeat(generation)
      @lock.synchronize { @members[id].heartbeat = [ [ generation, @members[id].heartbeat.first + 1 ].max, 0 ] }
    end

    def beat
      @lock.synchronize { @members[id].heartbeat = [ @members[id].heartbeat.first, @members[id].heartbeat.last + 1 ] }
    end

    def table = @lock.synchronize { @members.transform_values(&:to_h_plain) }

    # Takes over whatever is newer. What a heartbeat's value is doesn't matter, only
    # that it moves: then the node was alive a moment ago.
    def merge(table)
      @lock.synchronize do
        news = false
        table.each do |id, theirs|
          mine = @members[id]
          if mine.nil?
            mine = @members[id] = Member.new(theirs["address"], theirs["status"], theirs["version"], theirs["heartbeat"])
            @heard[id] = @clock.call
            news = true
          end
          if (rank(theirs["version"], theirs["status"]) <=> rank(mine.version, mine.status)) > 0
            mine.address, mine.status, mine.version = theirs.values_at("address", "status", "version")
            news = true
          end
          if id != @id && (theirs["heartbeat"] <=> mine.heartbeat) > 0
            mine.heartbeat = theirs["heartbeat"]
            @heard[id] = @clock.call
            @suspected.delete(id)
          end
        end
        changed if news
      end
    end

    def address(id) = @lock.synchronize { @members[id]&.address }
    def status(id = @id) = @lock.synchronize { @members[id]&.status }
    def with_status(*statuses) = @lock.synchronize { @members.select { |_, member| statuses.include?(member.status) }.keys.sort }
    def others = @lock.synchronize { @members.reject { |id, member| id == @id || member.status == "left" }.keys }

    def alive?(id)
      id == @id || @lock.synchronize { @heard.key?(id) && @clock.call - @heard[id] < @config.down_after }
    end

    # Heartbeats travel through others, so a node can be alive and still not be
    # reachable from here. After a failed call, look elsewhere first for a moment.
    def available?(id)
      alive?(id) && @lock.synchronize { !@suspected[id] || @clock.call >= @suspected[id] }
    end

    def suspect(id) = @lock.synchronize { @suspected[id] = @clock.call + @config.suspect_for }

    # --- Who owns what ---

    # Nodes responsible for a partition today. Reads ask them.
    def owners(partition) = current_ring.owners(partition, @config.n)

    # Nodes that are about to become responsible, while somebody joins or leaves.
    # They already get every write, but aren't asked yet: they may miss old ones.
    def pending(partition) = future_ring.owners(partition, @config.n) - owners(partition)

    # Everyone, starting with the owners. Those after them step in when one is down.
    def walk(partition) = current_ring.walk(partition)

    private

    def current_ring = ring("normal", "leaving")
    def future_ring = ring("normal", "joining")

    def ring(*statuses)
      @lock.synchronize { @rings[statuses] ||= Ring.new(with_status(*statuses)) }
    end

    # Same version, two statuses: two operators at once. Any rule will do, as long
    # as every node applies the same one.
    def rank(version, status) = [ version, ORDER.index(status) ]

    def changed
      @rings = {}
      File.write("#{@path}.tmp", JSON.generate(table))
      File.rename("#{@path}.tmp", @path)
    end

    def load
      @rings = {}
      return unless File.exist?(@path)

      JSON.parse(File.read(@path)).each do |id, saved|
        @members[id] = Member.new(*saved.values_at("address", "status", "version", "heartbeat"))
        @heard[id] = @clock.call
      end
    end
  end
end
