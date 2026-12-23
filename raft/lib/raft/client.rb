module Raft
  # Finds the leader and asks again until there is an answer. Each write carries this
  # client's name and a number, so asking again never writes twice. One question at a time.
  class Client
    class Unknown < StandardError; end

    def initialize(addresses, timeout: 8)
      @addresses = addresses.split(",").map { |address| address.split(":").then { |host, port| [ host, port.to_i ] } }
      @timeout = timeout
      @lines = {}
      @leader = rand(1..@addresses.size)
      @name = "c-#{SecureRandom.hex(6)}"
      @seq = 0
    end

    def get(key) = call({ "api" => "read", "key" => key })["value"]
    def put(key, value) = write("op" => "put", "key" => key, "value" => value)
    def cas(key, expect, value) = write("op" => "cas", "key" => key, "expect" => expect, "value" => value)
    def delete(key) = write("op" => "delete", "key" => key)
    def close = @lines.each_value(&:close)

    private

    def write(command) = call({ "api" => "write", "command" => command.merge("client" => @name, "seq" => @seq += 1) })["result"]
    def line(id) = @lines[id] ||= Line.new(*@addresses[id - 1])
    def next_one = @leader = @leader % @addresses.size + 1

    # Raises Unknown when time is up: a write may or may not have happened.
    def call(request)
      give_up_at = Raft.now + @timeout
      loop do
        begin
          return line(@leader).call(request)
        rescue Refused => e
          raise unless %w[not_leader not_ready lost timeout].include?(e.code)

          if e.code == "not_leader" && e.leader
            @leader = e.leader
          else
            next_one if %w[not_leader timeout].include?(e.code)
            sleep 0.02
          end
        rescue *Connection::FAILURES
          next_one
          sleep 0.02
        end
        raise Unknown, "no answer within #{@timeout} s" if Raft.now > give_up_at
      end
    end
  end
end
