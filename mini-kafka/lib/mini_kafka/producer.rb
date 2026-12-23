module MiniKafka
  # Sends records. Each partition has a thread, and one batch on its way. What comes
  # meanwhile is the next batch: under load they get big all by themselves.
  class Producer
    class Failed < StandardError; end

    # What `send` returns. `offset` waits, and raises when it wasn't possible.
    class Receipt
      attr_reader :topic, :partition

      def initialize(topic, partition)
        @topic = topic
        @partition = partition
        @answer = Queue.new
      end

      def done(result) = @answer << result

      def offset
        @result ||= @answer.pop
        @result.is_a?(Exception) ? raise(@result) : @result
      end
    end

    # acks: :all, committed; or 1, only the leader has it.
    def initialize(addresses, acks: :all, timeout: 30, compress: false, batch_bytes: 256 << 10, waiting: 100_000)
      @cluster = Cluster.new(addresses)
      @acks = acks
      @timeout = timeout
      @compress = compress
      @batch_bytes = batch_bytes
      @waiting = waiting
      @lanes = {}
      @next = rand(1000)
      @lock = Mutex.new
    end

    # The same key always goes to the same partition, and there the order is kept.
    def send(topic, value, key: nil, partition: nil)
      value = value.to_s
      raise ArgumentError, "too big" if value.bytesize + key.to_s.bytesize > Batch::MAX_SIZE - 1000

      count = (@cluster.partitions(topic) || @cluster.metadata(fresh: true)["topics"].dig(topic, "partitions") || raise(Refused, "unknown_topic")).size
      partition ||= key ? Zlib.crc32(key) % count : (@next += 1) % count
      raise ArgumentError, "no partition #{partition}" unless partition.between?(0, count - 1)

      receipt = Receipt.new(topic, partition)
      lane(topic, partition) << [ key, value, receipt ] # waits when too many wait already
      receipt
    end

    # Everything that was sent gets its answer.
    def close
      lanes = @lock.synchronize { @lanes.values }
      lanes.each { |queue, _| queue.close }
      lanes.each { |_, thread| thread.join }
    end

    private

    def lane(topic, partition)
      @lock.synchronize do
        @lanes[[ topic, partition ]] ||= begin
          queue = SizedQueue.new(@waiting)
          [ queue, Thread.new { run(topic, partition, queue) } ]
        end
      end.first
    end

    def run(topic, partition, queue)
      id = nil
      sequence = 0
      line = nil
      more = nil
      while (first = more || queue.pop)
        more = nil
        records = [ first ]
        size = first[1].bytesize
        while records.size < 10_000 && !queue.empty? && (one = queue.pop(true))
          size += one[1].bytesize + one[0].to_s.bytesize + 8
          break more = one if size > @batch_bytes

          records << one
        end
        if id.nil?
          id = SecureRandom.random_number(1..(1 << 63))
          sequence = 0
        end
        batch = Batch.build(records.map { |record| record.first(2) }, producer: id, sequence:, compress: @compress)
        result, line = deliver(topic, partition, batch, line)
        # Nobody knows whether a failed batch is there. A new id, so that the next one isn't
        # refused for the gap.
        result.is_a?(Exception) ? id = nil : sequence += records.size
        records.each_with_index { |(_, _, receipt), i| receipt.done(result.is_a?(Exception) ? result : result + i) }
      end
    ensure
      line&.last&.close
    end

    # The same batch until there is an answer. The broker knows it by its sequence and never
    # keeps it twice.
    def deliver(topic, partition, batch, line)
      give_up_at = MiniKafka.now + @timeout
      pause = 0.02
      begin
        address = @cluster.address(@cluster.leader(topic, partition))
        if line.nil? || line[0] != address
          line&.last&.close
          # A frozen broker never answers. Ask the next leader then.
          line = [ address, Line.new(*address, timeout: 2.5) ]
        end
        answer, = line[1].call({ "api" => "produce", "topic" => topic, "partition" => partition, "acks" => @acks, "timeout_ms" => 1500 }, batch)
        [ answer["offset"], line ]
      rescue Refused, *Connection::FAILURES => e
        again = !e.is_a?(Refused) || Cluster::AGAIN.include?(e.code)
        return [ Failed.new("#{topic}-#{partition}: #{e.message}"), line ] if !again || MiniKafka.now > give_up_at

        sleep pause
        pause = [ pause * 2, 0.5 ].min
        begin
          @cluster.metadata(fresh: true)
        rescue *Connection::FAILURES
          nil
        end
        retry
      end
    end
  end
end
