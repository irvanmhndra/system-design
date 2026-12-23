module MiniKafka
  # How everybody talks: over TCP, a question and its answer, both as
  #   length 4 | length of the JSON 4 | JSON | batches as they are on the disk
  module Wire
    LIMIT = 8 << 20

    module_function

    def write(socket, head, body = "".b)
      json = JSON.generate(head).b
      socket.write([ 4 + json.bytesize + body.bytesize, json.bytesize ].pack("NN") << json << body)
    end

    # nil at the end.
    def read(socket)
      start = socket.read(8) or return
      raise IOError, "cut off" if start.bytesize < 8

      length, json = start.unpack("NN")
      raise IOError, "not our protocol" if length > LIMIT || length < 4 || json > length - 4

      rest = socket.read(length - 4)
      raise IOError, "cut off" if rest.nil? || rest.bytesize < length - 4

      [ JSON.parse(rest.byteslice(0, json).force_encoding("UTF-8")), rest.byteslice(json..) ]
    rescue JSON::ParserError
      raise IOError, "not our protocol"
    end
  end

  # Answers with what the block returns: a Hash, or a Hash and bytes. One thread for
  # each connection.
  class Server
    attr_reader :port

    def initialize(port, &handler)
      @handler = handler
      @server = TCPServer.new("127.0.0.1", port)
      @port = @server.addr[1]
      @sockets = {}
      @lock = Mutex.new
      @thread = Thread.new { accept }
    end

    def close
      @closed = true
      @server.close
      @thread.join
      @lock.synchronize { @sockets.keys }.each { |socket| socket.close rescue nil }
    end

    private

    def accept
      loop do
        socket = @server.accept
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        @lock.synchronize { @sockets[socket] = true }
        Thread.new { serve(socket) }
      end
    rescue IOError, SystemCallError
      raise unless @closed
    end

    def serve(socket)
      while (request, body = Wire.read(socket))
        head, bytes = answer(request, body)
        Wire.write(socket, head, bytes || "".b)
      end
    rescue IOError, SystemCallError
      nil # gone
    ensure
      @lock.synchronize { @sockets.delete(socket) }
      socket.close
    end

    def answer(request, body)
      @handler.call(request, body)
    rescue Refused => e
      { "error" => e.code, "message" => e.message }
    rescue StandardError => e
      warn "#{request['api']}: #{e.class}: #{e.message}", e.backtrace.first(4) unless @closed
      { "error" => "internal", "message" => "something is broken here" }
    end
  end

  # One question at a time.
  class Connection
    FAILURES = [ IOError, SystemCallError ].freeze # IO::TimeoutError is an IOError

    def initialize(host, port, timeout: 5)
      @socket = Socket.tcp(host, port, connect_timeout: 1)
      @socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      @socket.timeout = timeout
    end

    attr_reader :socket

    def call(request, body = "".b)
      ask(request, body)
      answer
    end

    def ask(request, body = "".b) = Wire.write(@socket, request, body)

    def answer
      head, body = Wire.read(@socket)
      raise IOError, "hung up" if head.nil?
      raise Refused.new(head["error"], head["message"]) if head["error"]

      [ head, body ]
    end

    def close = @socket.close
  end

  # The same, but it connects when needed, and again after a failure.
  class Line
    def initialize(host, port, timeout: 5)
      @args = [ host, port ]
      @timeout = timeout
      @lock = Mutex.new
    end

    def call(request, body = "".b)
      @lock.synchronize do
        @connection ||= Connection.new(*@args, timeout: @timeout)
        @connection.call(request, body)
      rescue *Connection::FAILURES
        # The answer could still arrive and would be taken for the next one's.
        @connection&.close
        @connection = nil
        raise
      end
    end

    def close
      @connection&.close
    end
  end
end
