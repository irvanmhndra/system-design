module Raft
  # What the log is for: a small key-value store. Applied in the same order everywhere,
  # it is the same everywhere.
  #
  # A client may send the same command twice, because the answer got lost. Each
  # command carries the client and a number; the store remembers the last answer of
  # each client and gives it again. So every write happens once.
  class Store
    SESSIONS = 1000

    def initialize(dump = nil)
      @data = dump ? dump["data"].dup : {}
      @sessions = dump ? dump["sessions"].to_h { |client, seq, result| [ client, [ seq, result ] ] } : {}
    end

    def get(key) = @data[key]
    def size = @data.size

    def apply(command)
      return if command.nil? # what a new leader writes first

      client, seq = command.values_at("client", "seq")
      if (last = @sessions[client])
        return last[1] if seq == last[0]
        return { "ok" => false, "error" => "old" } if seq < last[0] # it has moved on; this answer is gone
      end
      key = command["key"]
      result = case command["op"]
      when "put"
        @data[key] = command["value"]
        { "ok" => true }
      when "delete" then { "ok" => !@data.delete(key).nil? }
      when "cas"
        if @data[key] == command["expect"]
          @data[key] = command["value"]
          { "ok" => true }
        else
          { "ok" => false, "value" => @data[key] }
        end
      end
      @sessions.delete(client)
      @sessions[client] = [ seq, result ]
      @sessions.shift if @sessions.size > SESSIONS # the one that was quiet longest
      result
    end

    def dump = { "data" => @data.dup, "sessions" => @sessions.map { |client, (seq, result)| [ client, seq, result ] } }
    def digest = Digest::SHA256.hexdigest(JSON.generate(dump))[0, 16]
  end
end
