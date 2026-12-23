module Raft
  # One member as a process: the network and the disk around a Node. One thread
  # changes everything, in rounds: take all that came, write it to the disk, then send
  # and answer. Like the order book: no locks, and one fsync for many.
  class Server
    TICK = 0.05
    ANSWER_WITHIN = 1.0

    attr_reader :port

    def initialize(id, ids, addresses, dir, port:, tick: TICK, election: 10, heartbeat: 2, compact: 1000, reads: :safe, check_quorum: true, sync: true, on_failure: method(:die))
      @id = id
      @addresses = addresses # id => [host, port], looked up when connecting
      @tick = tick
      @compact = compact
      @reads_mode = reads
      @on_failure = on_failure
      @storage = Storage::Disk.new(dir, sync:)
      @node = Node.new(id, ids, @storage, election:, heartbeat:, random: Random.new, check_quorum:)
      @store = Store.new(@storage.snapshot["data"])
      @inbox = Queue.new
      @blocked = Set.new.freeze
      @senders = {}
      @writes = {}
      @reads = {}
      @waiting = []
      @read_id = 0
      @listener = TCPServer.new("127.0.0.1", port)
      @port = @listener.addr[1]
      @sockets = {}
      @lock = Mutex.new
      @threads = [ Thread.new { accept }, Thread.new { ticking }, Thread.new { run } ]
    end

    def close
      @closed = true
      @listener.close
      @inbox << [ :stop ]
      @threads.each(&:join)
      @lock.synchronize { @sockets.keys }.each { |socket| socket.close rescue nil }
      @senders.each_value(&:close)
      @storage.close
    end

    private

    def die(error)
      warn "node #{@id} stops: #{error.class}: #{error.message}", error.backtrace.to_a.first(5)
      exit!(1)
    end

    def accept
      loop do
        socket = @listener.accept
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        @lock.synchronize { @sockets[socket] = true }
        Thread.new { serve(socket) }
      end
    rescue IOError, SystemCallError
      raise unless @closed
    end

    def serve(socket)
      while (head = Wire.read(socket))
        next @inbox << [ :peer, head["message"] ] if head["api"] == "raft" # one way

        Wire.write(socket, answer(head))
      end
    rescue IOError, SystemCallError
      nil
    ensure
      @lock.synchronize { @sockets.delete(socket) }
      socket.close
    end

    def ticking
      until @closed
        sleep @tick
        @inbox << [ :tick ]
      end
    end

    # In the thread of the connection. Checked here, before it is in the log forever.
    def answer(request)
      case request["api"]
      when "write" then ask(:write, check(request["command"]))
      when "read"
        raise Refused, "invalid" unless key?(request["key"])

        ask(:read, request["key"])
      when "status" then ask(:status)
      when "block" # whom not to send to: a network that is cut
        peers = request["peers"]
        raise Refused, "invalid" unless peers.is_a?(Array) && peers.all?(Integer)

        @blocked = Set.new(peers).freeze
        {}
      else raise Refused, "unknown_api"
      end
    rescue Refused => e
      refusal(e)
    end

    def ask(*item)
      answer = Queue.new
      @inbox << [ *item, answer ]
      answer.pop(timeout: ANSWER_WITHIN) || { "error" => "timeout", "message" => "no answer in time; it may still happen" }
    end

    def refusal(error) = { "error" => error.code, "message" => error.message, "leader" => error.leader }.compact
    def key?(key) = key.is_a?(String) && key.match?(/\A[\w.:-]{1,100}\z/)
    def text?(text) = text.is_a?(String) && text.bytesize <= 10_000

    def check(command)
      valid = command.is_a?(Hash) && %w[put cas delete].include?(command["op"]) && key?(command["key"]) &&
              command["client"].is_a?(String) && command["client"].match?(/\A[\w-]{1,60}\z/) && command["seq"].is_a?(Integer) && command["seq"].between?(1, 1 << 62) &&
              (command["op"] == "delete" || text?(command["value"])) && (command["op"] != "cas" || command["expect"].nil? || text?(command["expect"]))
      raise Refused.new("invalid", "a command is op (put, cas or delete), key, value, expect, client and seq") unless valid

      command.slice("op", "key", "value", "expect", "client", "seq")
    end

    def run
      loop do
        items = [ @inbox.pop ]
        items << @inbox.pop(true) while items.size < 2000 && !@inbox.empty?
        return if items.any? { |kind, *| kind == :stop }

        items.each { |kind, *args| handle(kind, *args) }
        round
      end
    rescue Exception => e # rubocop:disable Lint/RescueException -- the disk failed or there is a bug: stop, the others go on
      @on_failure.call(e)
    end

    def handle(kind, *args)
      case kind
      when :tick then @node.tick
      when :peer then @node.step(args[0])
      when :write then write(*args)
      when :read then read(*args)
      when :status then args[0] << status
      end
    end

    def write(command, answer)
      index, term = @node.propose(command)
      @writes[index] = [ term, answer ]
    rescue Refused => e
      answer << refusal(e)
    end

    def read(key, answer)
      # Without asking the others: what most databases do, and wrong when this one is cut off.
      if @reads_mode == :local
        raise Refused.new("not_leader", leader: @node.leader) unless @node.leader?

        return answer << { "value" => @store.get(key) }
      end
      @reads[@read_id += 1] = [ key, answer ]
      @node.read(@read_id)
    rescue Refused => e
      @reads.delete(@read_id)
      answer << refusal(e)
    end

    def round
      @node.replicate
      if (snapshot = @node.restore!)
        @store = Store.new(snapshot["data"])
        # Asked here when this one led; whether they happened, only asking again tells.
        @writes.reject! { |index, (_, answer)| index <= snapshot["index"] && answer << { "error" => "timeout" } }
      end
      @storage.sync
      blocked = @blocked
      @node.messages!.each { |message| sender(message["to"]).push(message) unless blocked.include?(message["to"]) }
      @node.committed_entries!.each do |index, term, command|
        result = @store.apply(command)
        wanted, answer = @writes.delete(index)
        answer&.push(wanted == term ? { "result" => result } : { "error" => "lost", "message" => "another leader came first; send it again" })
      end
      @node.ready_reads!.each { |ctx, index| index ? @waiting << [ index, ctx ] : fail_read(ctx) }
      @waiting.reject! do |index, ctx|
        next false if index > @node.applied

        key, answer = @reads.delete(ctx)
        answer&.push({ "value" => @store.get(key) })
      end
      @node.compact(@node.applied, @store.dump) if @node.applied - @storage.snapshot_index >= @compact
    end

    def fail_read(ctx)
      _, answer = @reads.delete(ctx)
      answer&.push({ "error" => "not_leader", "leader" => @node.leader }.compact)
    end

    def sender(peer) = @senders[peer] ||= Sender.new(-> { @addresses[peer] })

    def status
      first = [ @storage.snapshot_index + 1, @storage.last_index - 11 ].max
      tail = @storage.entries(first, @storage.last_index - first + 1).each_with_index.map do |(term, command), i|
        [ first + i, term, command && "#{command['op']} #{command['key']}" ]
      end
      { "id" => @id, "role" => @node.role.to_s, "term" => @node.term, "leader" => @node.leader, "commit" => @node.commit, "applied" => @node.applied,
        "last_index" => @storage.last_index, "snapshot_index" => @storage.snapshot_index, "digest" => @store.digest, "keys" => @store.size,
        "blocked" => @blocked.to_a.sort, "tail" => tail }
    end
  end

  # Sends to one other node, in its own thread, whatever it can. What doesn't arrive
  # Raft sends again.
  class Sender
    def initialize(address)
      @address = address
      @queue = Queue.new
      @thread = Thread.new { run }
    end

    def push(message)
      @queue << message if @queue.size < 10_000
    end

    def close
      @queue.close
      @thread.join
      @socket&.close
    end

    private

    def run
      while (first = @queue.pop)
        batch = [ first ]
        batch << @queue.pop(true) while !@queue.empty? && batch.size < 500
        deliver(batch)
      end
    end

    def deliver(batch)
      @socket ||= connect or return
      @socket.write(batch.map { |message| Wire.frame({ "api" => "raft", "message" => message }) }.join)
    rescue IOError, SystemCallError
      @socket&.close rescue nil
      @socket = nil
    end

    def connect
      host, port = @address.call
      return unless host

      Socket.tcp(host, port, connect_timeout: 0.2).tap do |socket|
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        socket.timeout = 0.5 # a frozen node takes nothing more
      end
    rescue IOError, SystemCallError
      nil
    end
  end
end
