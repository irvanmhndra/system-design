module Transactions
  # Answers questions over TCP, a thread per connection.
  class Service
    attr_reader :port

    def initialize(port, &handler)
      @handler = handler
      @listener = TCPServer.new("127.0.0.1", port)
      @port = @listener.addr[1]
      @sockets = Set.new
      @lock = Mutex.new
      @thread = Thread.new { accept }
    end

    def close
      @closed = true
      @listener.close
      @thread.join
      @lock.synchronize { @sockets.dup }.each { |socket| socket.close rescue nil }
    end

    private

    def accept
      loop do
        socket = @listener.accept
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        @lock.synchronize { @sockets << socket }
        Thread.new { serve(socket) }
      end
    rescue IOError, SystemCallError
      raise unless @closed
    end

    def serve(socket)
      while (request = Wire.read(socket))
        answer = begin
          @handler.(request)
        rescue Refused => e
          { "error" => e.code, "message" => e.message }
        rescue StandardError => e
          warn "#{e.class}: #{e.message}", e.backtrace.first(4)
          { "error" => "internal", "message" => "something went wrong here" }
        end
        Wire.write(socket, answer)
      end
    rescue IOError, SystemCallError
      nil
    ensure
      @lock.synchronize { @sockets.delete(socket) }
      socket.close
    end
  end

  # One process per directory.
  def self.lock(dir)
    FileUtils.mkdir_p(dir)
    file = File.open(File.join(dir, "lock"), "w")
    return file if file.flock(File::LOCK_EX | File::LOCK_NB)

    file.close
    raise Refused.new("busy", "another process uses #{dir}")
  end

  def self.address(text) = text.split(":").then { |host, port| [ host, Integer(port) ] }

  # A shard as a process. Answers only once the journal is on the disk, and asks the
  # coordinator about what it promised long ago.
  class ShardServer
    ASK_EVERY = 0.3
    IN_DOUBT_AFTER = 1.5
    WAIT_AT_MOST = 0.5 # for a lock, as the older one; the coordinator waits 1 s for an answer

    attr_reader :port

    def initialize(index, shards, dir, port:, coordinator:, sync: true, ask_every: ASK_EVERY, in_doubt_after: IN_DOUBT_AFTER)
      @lock_file = Transactions.lock(dir)
      @journal = Journal::Disk.new(File.join(dir, "journal"), sync:)
      @shard = Shard.new(index, shards, @journal)
      @journal.wait
      @mutex = Mutex.new
      @released = ConditionVariable.new
      @coordinator = coordinator
      @ask_every = ask_every
      @in_doubt_after = in_doubt_after
      @service = Service.new(port) { |request| handle(request) }
      @port = @service.port
      @resolver = Thread.new { resolve }
    end

    def close
      @closed = true
      @resolver.join
      @service.close
      @journal.close
      @lock_file.close
    end

    private

    def handle(request)
      give_up_at = Transactions.now + WAIT_AT_MOST
      answer, written = @mutex.synchronize do
        loop do
          answer = @shard.handle(request)
          break [ answer, @journal.written ] unless answer["vote"] == "wait"

          left = give_up_at - Transactions.now
          break [ @shard.refuse(request["tx"], "waited for a lock in vain"), @journal.written ] if left <= 0

          @released.wait(@mutex, left)
        end
      end
      @released.broadcast if %w[commit abort].include?(request["api"])
      @journal.wait(written)
      answer
    end

    def resolve
      line = Line.new(*@coordinator)
      until @closed
        sleep @ask_every
        begin
          @mutex.synchronize { @shard.in_doubt(@in_doubt_after) }.each do |tx|
            decision = line.call({ "api" => "status", "tx" => tx })["status"]
            handle({ "api" => decision, "tx" => tx }) if %w[commit abort].include?(decision)
          end
        rescue Refused, *Connection::FAILURES
          nil # the coordinator is down: keep waiting, with the accounts locked
        end
      end
      line.close
    end
  end

  # The coordinator as a process. A failpoint makes it die at one chosen moment, to see
  # what the others do then.
  class CoordinatorServer
    FAILPOINTS = %w[after_votes after_decision mid_commit saga_after_debit].freeze

    attr_reader :port

    def initialize(dir, port:, shards:, sync: true, on_failpoint: ->(_) { exit!(1) })
      @lock_file = Transactions.lock(dir)
      @journal = Journal::Disk.new(File.join(dir, "journal"), sync:)
      @shards = shards
      @pools = shards.map { Queue.new }
      @on_failpoint = on_failpoint
      @coordinator = Coordinator.new(@journal, shards.size, call: method(:call), failpoint: method(:failpoint))
      @service = Service.new(port) { |request| handle(request) }
      @port = @service.port
      @background = Thread.new { background }
    end

    def close
      @closed = true
      @background.join
      @service.close
      @pools.each { |pool| pool.size.times { pool.pop.close } }
      @journal.close
      @lock_file.close
    end

    private

    def handle(request)
      case request["api"]
      when "transfer" then @coordinator.transfer(request)
      when "audit" then @coordinator.audit
      when "status"
        raise Refused, "invalid" unless request["tx"].is_a?(String)

        { "status" => @coordinator.status(request["tx"]) }
      when "overview" then @coordinator.overview.merge("armed" => @armed)
      when "failpoint"
        raise Refused.new("invalid", "a failpoint is one of #{FAILPOINTS.join(', ')}, or null") unless request["at"].nil? || FAILPOINTS.include?(request["at"])

        @armed = request["at"]
        {}
      else raise Refused, "unknown_api"
      end
    end

    def failpoint(name)
      @on_failpoint.(name) if @armed == name
    end

    def call(shard, request)
      line = begin
        @pools[shard].pop(true)
      rescue ThreadError
        Line.new(*@shards[shard])
      end
      line.call(request)
    rescue *Connection::FAILURES
      raise Unreachable
    ensure
      @pools[shard] << line if line
    end

    # Commits that a shard didn't hear of yet, and sagas of a coordinator that died.
    def background
      until @closed
        sleep 0.3
        @coordinator.resend!
        @coordinator.unfinished_sagas.each { |id| Thread.new { @coordinator.resume(id) } }
      end
    end
  end
end
