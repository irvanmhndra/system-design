module Rides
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
        break if answer == :hang_up # pretend the answer got lost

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

  # Shard addresses, given in the order of SHARDS.
  def self.shard_addresses(text) = SHARDS.zip(text.split(",").map { |address| address(address) }).to_h
end
