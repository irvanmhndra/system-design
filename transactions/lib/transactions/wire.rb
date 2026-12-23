module Transactions
  # Length 4 | JSON, a question and its answer.
  module Wire
    LIMIT = 4 << 20

    module_function

    def write(socket, head) = JSON.generate(head).b.then { |json| socket.write([ json.bytesize ].pack("N") << json) }

    # nil at the end.
    def read(socket)
      start = socket.read(4) or return
      raise IOError, "cut off" if start.bytesize < 4

      length = start.unpack1("N")
      raise IOError, "not our protocol" if length > LIMIT

      json = socket.read(length)
      raise IOError, "cut off" if json.nil? || json.bytesize < length

      head = JSON.parse(json.force_encoding("UTF-8"))
      raise IOError, "not our protocol" unless head.is_a?(Hash)

      head
    rescue JSON::ParserError, EncodingError
      raise IOError, "not our protocol"
    end
  end

  # One question at a time.
  class Connection
    FAILURES = [ IOError, SystemCallError ].freeze # IO::TimeoutError is an IOError

    def initialize(host, port, timeout: 1.0)
      @socket = Socket.tcp(host, port, connect_timeout: 0.5)
      @socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      @socket.timeout = timeout
    end

    def call(request)
      Wire.write(@socket, request)
      head = Wire.read(@socket) or raise IOError, "hung up"
      raise Refused.new(head["error"], head["message"] || head["error"].tr("_", " ")) if head["error"]

      head
    end

    def close = @socket.close
  end

  # The same, connecting when needed, and again after a failure.
  class Line
    def initialize(host, port, timeout: 1.0)
      @args = [ host, port ]
      @timeout = timeout
    end

    def call(request)
      @connection ||= Connection.new(*@args, timeout: @timeout)
      @connection.call(request)
    rescue *Connection::FAILURES
      close # an answer that still comes would be taken for the next question's
      raise
    end

    def close
      @connection&.close
      @connection = nil
    end
  end
end
