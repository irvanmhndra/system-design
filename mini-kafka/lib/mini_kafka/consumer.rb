module MiniKafka
  # Reads topics together with the other members of its group.
  #
  #   consumer.each { |record| ... }
  #
  # A record counts as done when the block has returned. After a crash the last ones come
  # again: at least once, so what the block does must not mind that.
  class Consumer
    Record = Struct.new(:topic, :partition, :offset, :key, :value, :time)

    attr_reader :member

    def initialize(addresses, group:, topics:, from: :earliest, max_bytes: 512 << 10)
      @cluster = Cluster.new(addresses)
      @group = group
      @topics = Array(topics)
      @from = from
      @max_bytes = max_bytes
      @connections = {} # broker => [connection, what was asked, when]
      @positions = {} # [topic, partition] => next offset. Only what is mine
      @committed = {}
      @beat_at = 0
      begin_again
    end

    def assigned = @positions.keys

    # Up to `timeout` seconds for some records, [] if there are none. Calling it again means:
    # the ones before are done. Call it more often than the session (3 s) lasts,
    # or the group believes that this member is dead.
    def poll(timeout = 1)
      give_up_at = MiniKafka.now + timeout
      loop do
        lose_all if MiniKafka.now > @valid_until
        beat if MiniKafka.now >= @beat_at
        hang_up
        ask
        left = [ give_up_at, @beat_at ].min - MiniKafka.now
        waiting = @connections.select { |_, (_, asked)| asked }
        if waiting.empty?
          sleep left.clamp(0, 0.05)
        else
          ready, = IO.select(waiting.map { |_, (connection, *)| connection.socket }, nil, nil, [ left, 0 ].max)
          records = waiting.select { |_, (connection, *)| ready&.include?(connection.socket) }.flat_map { |broker, _| take(broker) }
          return records if records.any?
        end
        return [] if MiniKafka.now >= give_up_at
      end
    end

    # Writes down that everything from the last poll is done. false: some of it
    # belongs to another member by now, who will do it again.
    def commit
      offsets = @positions.reject { |one, offset| @committed[one] == offset }
      return true if offsets.empty?

      coordinator_call({ "api" => "group_commit", "offsets" => offsets.map { |one, offset| [ *one, offset ] } })
      @committed.merge!(offsets)
      true
    rescue Refused, *Connection::FAILURES
      @beat_at = 0
      false
    end

    def each
      until @closed
        poll.each { |record| yield record }
        commit
      end
    end

    # The others take over at once instead of after the session.
    def close
      @closed = true
      commit
      coordinator_call({ "api" => "group_leave" })
    rescue Refused, *Connection::FAILURES
      nil
    ensure
      drop_everything
    end

    # As if the process had died.
    def drop_everything
      @connections.each_value { |connection, *| connection.close }
      @connections.clear
      @coordinator&.close
      @coordinator = nil
    end

    private

    def begin_again
      @member = "#{Socket.gethostname[/\A[\w-]+/]}-#{SecureRandom.hex(4)}"
      @beat = 0
      @valid_until = Float::INFINITY
      @positions = {}
      @committed = {}
    end

    # Nobody has heard from me for so long that others may have my partitions.
    def lose_all
      begin_again
      @beat_at = 0
    end

    def beat
      sent = MiniKafka.now
      @beat_at = sent + 0.5
      answer = coordinator_call({ "api" => "group_heartbeat", "beat" => @beat += 1, "topics" => @topics, "owned" => @positions.keys })
      @valid_until = sent + answer["session"]
      mine = answer["assigned"]
      if (gone = @positions.keys - mine).any?
        commit # they are done, or poll wouldn't have been called
        gone.each { |one| @positions.delete(one) || @committed.delete(one) }
        @beat_at = 0 # so that the next owner needn't wait
      end
      start(mine - @positions.keys) if (mine - @positions.keys).any?
    rescue Refused, *Connection::FAILURES
      @beat_at = MiniKafka.now + 0.1
    end

    def start(new)
      known = coordinator_call({ "api" => "group_offsets" })["offsets"].to_h { |topic, partition, offset| [ [ topic, partition ], offset ] }
      new.each do |one|
        @committed[one] = known[one]
        @positions[one] = known[one] || (@from == :latest ? look_up(one, "committed") : 0)
      end
    end

    def coordinator_call(request)
      @coordinator ||= begin
        @cluster.any({ "api" => "coordinator" }) unless @cluster.partitions(OFFSETS)
        count = (@cluster.partitions(OFFSETS) || @cluster.metadata(fresh: true)["topics"].dig(OFFSETS, "partitions") || raise(Refused, "not_leader")).size
        Line.new(*@cluster.address(@cluster.leader(OFFSETS, Zlib.crc32(@group) % count)), timeout: 2.5)
      end
      @coordinator.call({ "group" => @group, "member" => @member, **request })[0]
    rescue Refused, *Connection::FAILURES => e
      raise if e.is_a?(Refused) && e.code == "not_yours"

      @coordinator&.close
      @coordinator = nil
      refresh
      raise
    end

    def refresh
      @cluster.metadata(fresh: true)
    rescue *Connection::FAILURES
      nil
    end

    # A frozen machine doesn't hang up, it only says nothing. By now another one leads.
    def hang_up
      silent = @connections.select { |_, (_, asked, at)| asked && MiniKafka.now - at > 2 }
      return if silent.empty?

      silent.each_key { |broker| @connections.delete(broker).first.close }
      refresh
    end

    # One open question to each leader. They all wait there at the same time.
    def ask
      busy = @connections.values.flat_map { |_, asked| asked.to_a }.map(&:first)
      free = @positions.reject { |one, _| busy.include?(one) }.group_by { |one, _| @cluster.leader(*one) }
      free.each do |broker, wanted|
        next if @connections[broker]&.at(1)

        connection = @connections[broker]&.first || Connection.new(*@cluster.address(broker))
        wanted = wanted.shuffle # so that none is always last when the answer gets full
        connection.ask({ "api" => "fetch", "max_bytes" => @max_bytes, "wait_ms" => 500, "partitions" => wanted.map { |(topic, partition), offset| { "topic" => topic, "partition" => partition, "offset" => offset } } })
        @connections[broker] = [ connection, wanted, MiniKafka.now ]
      end
    rescue Refused, *Connection::FAILURES
      refresh
      sleep 0.05
    end

    def take(broker)
      connection, asked = @connections[broker]
      answer, body = connection.answer
      @connections[broker] = [ connection, nil ]
      at = 0
      asked.zip(answer["partitions"]).flat_map do |(one, offset), found|
        bytes = body.byteslice(at, found["size"].to_i)
        at += bytes.bytesize
        next [] unless @positions[one] == offset # not mine any more

        case found["error"]
        when nil then unpack(one, offset, bytes)
        when "out_of_range" # deleted before I came. Go on with the oldest there is
          @positions[one] = look_up(one, "start")
          []
        else
          refresh
          sleep 0.05
          []
        end
      end
    rescue Refused, *Connection::FAILURES
      @connections.delete(broker)&.first&.close
      refresh
      []
    end

    # field: "start", the oldest there is, or "committed", the end.
    def look_up((topic, partition), field)
      connection = Connection.new(*@cluster.address(@cluster.leader(topic, partition)))
      connection.call({ "api" => "describe" })[0]["partitions"].find { |one| one.values_at("topic", "partition") == [ topic, partition ] }.fetch(field)
    ensure
      connection&.close
    end

    def unpack(one, offset, bytes)
      records = []
      Batch.each(bytes) do |batch, info|
        Batch.records(batch, info).each_with_index do |(key, value), i|
          records << Record.new(*one, info.base + i, key, value, info.time) if info.base + i >= offset # a batch comes whole
        end
        @positions[one] = info.next_offset
      end
      records
    end
  end
end
