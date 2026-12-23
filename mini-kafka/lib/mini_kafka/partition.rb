module MiniKafka
  # One broker's copy of a partition, as leader or follower.
  #
  # The leader takes all writes, the followers fetch from it. Those that keep up are
  # "in sync" (isr). A record is committed when all in-sync copies have it: only then
  # do consumers see it. The next leader is always one that was in sync, so what is
  # committed survives. `committed` is the offset where that ends (Kafka: high watermark).
  class Partition
    attr_reader :topic, :index, :log, :leader, :epoch, :isr, :committed, :replicas

    def initialize(topic, index, me, log)
      @topic = topic
      @index = index
      @me = me
      @log = log
      @lock = Monitor.new
      @version = -1
      @epoch = -1
      @isr = []
      @replicas = []
      @min_isr = 1
      @committed = log.start_offset
      @waiting = { append: [], commit: [] }
      @copies = {}
    end

    def leader? = @leader == @me

    # What the controller decided. Can come late or twice, never backwards.
    def update(state, min_isr, now)
      @lock.synchronize do
        return if state["version"] <= @version

        @version, @leader, @isr, @replicas = state.values_at("version", "leader", "isr", "replicas")
        @min_isr = min_isr
        @joining = nil
        if state["epoch"] > @epoch
          @epoch = state["epoch"]
          @epoch_start = @log.end_offset
          # Nothing is known about the others until they ask.
          @copies = (@replicas - [ @me ]).to_h { |id| [ id, { end: nil, caught_up: now, asked: now, end_then: 0 } ] }
        end
        commit
        wake(:append)
        wake(:commit)
      end
    end

    # From a producer. Returns [offset, epoch]; committed or not is another question.
    def produce(bytes, all:)
      info = Batch.info(bytes)
      raise Refused, "invalid_batch" unless Batch.whole?(bytes, info) && bytes.bytesize <= Batch::MAX_SIZE

      @lock.synchronize do
        lead!
        raise Refused.new("not_enough_replicas", "only #{@isr.size} in sync, #{@min_isr} needed") if all && @isr.size < @min_isr

        if (last = @log.producers[info.producer])
          sequence, count, base = last
          return [ base, @epoch ] if info.sequence == sequence && info.count == count # sent again: the answer got lost
          raise Refused.new("out_of_order", "expected #{sequence + count}, got #{info.sequence}") unless info.sequence == sequence + count
        end
        base = @log.end_offset
        @log.append(Batch.stamp(bytes, base, @epoch))
        commit
        wake(:append)
        [ base, @epoch ]
      end
    end

    # Waits until the record before this offset is committed. A new epoch means
    # nobody here knows; the producer asks the new leader, who knows its sequence.
    def wait_committed(offset, epoch, deadline)
      waiting(:commit) do |bell|
        loop do
          @lock.synchronize do
            raise Refused, "not_leader" unless leader? && @epoch == epoch
            return if @committed >= offset
          end
          left = deadline - MiniKafka.now
          raise Refused, "timeout" if left <= 0

          bell.pop(timeout: left)
        end
      end
    end

    def read(offset, max)
      @lock.synchronize do
        lead!
        # A new leader may not know yet how far the old one had committed.
        offset > @committed && offset <= @log.end_offset ? "".b : @log.read(offset, max, @committed)
      end
    end

    # A follower asks for what comes after its end. That is also how the leader
    # learns what it has.
    def read_as_follower(id, offset, epoch, last_epoch, max, now)
      @lock.synchronize do
        lead!
        raise Refused, epoch < @epoch ? "old_epoch" : "not_leader" if epoch != @epoch
        copy = @copies[id] or raise Refused, "not_a_replica"
        return { "reset" => @log.start_offset } if offset < @log.start_offset || (last_epoch.nil? && offset > @log.end_offset)

        # Does it have the same as I up to here? An old leader can have records that
        # never got to anybody else. The epochs tell where the two parted.
        if last_epoch && (offset > @log.end_offset || (offset > @log.start_offset && @log.epoch_at(offset - 1) != last_epoch))
          return { "parted" => @log.end_of_epoch(last_epoch) }
        end

        if offset >= @log.end_offset
          copy[:caught_up] = now
        elsif offset >= copy[:end_then] # it has all that there was when it asked last time
          copy[:caught_up] = [ copy[:caught_up], copy[:asked] ].max
        end
        copy.update(end: offset, asked: now, end_then: @log.end_offset)
        commit
        { "committed" => @committed, "bytes" => @log.read(offset, max) }
      end
    end

    # What a follower asks for, or nil if this isn't one.
    def question
      @lock.synchronize { { "offset" => @log.end_offset, "epoch" => @epoch, "last_epoch" => @log.last_epoch } if @leader && !leader? && @replicas.include?(@me) }
    end

    # The answer to it. Useless when the leader has changed since.
    def follow(epoch, answer)
      @lock.synchronize do
        return if leader? || @epoch != epoch

        if answer["reset"]
          @log.reset(answer["reset"])
          @committed = answer["reset"]
        elsif answer["parted"]
          its_epoch, its_end = answer["parted"]
          mine = its_epoch ? @log.end_of_epoch(its_epoch)[1] : @log.start_offset
          @log.truncate([ its_end, mine ].min)
        else
          Batch.each(answer["bytes"]) do |bytes, info|
            next if info.base < @log.end_offset # answered twice
            raise Batch::Corrupt, "damaged on the way" unless Batch.whole?(bytes, info)

            @log.append(bytes, info)
          end
          @committed = [ @committed, [ answer["committed"], @log.end_offset ].min ].max
        end
      end
    end

    # The leader's wish for another isr, for the controller to decide. nil if it is fine.
    def isr_wish(now, lag)
      @lock.synchronize do
        return unless leader?

        wish = @replicas.select do |id|
          next true if id == @me

          copy = @copies[id]
          fresh = now - copy[:caught_up] <= lag
          @isr.include?(id) ? fresh : fresh && copy[:end] && copy[:end] >= @committed && copy[:end] >= @epoch_start
        end
        return if wish.sort == @isr.sort

        # From now on the controller could make them leader, also if its answer gets
        # lost. So they count already. Those to be removed count until it says so.
        @joining = wish - @isr
        { "topic" => @topic, "partition" => @index, "epoch" => @epoch, "version" => @version, "isr" => wish }
      end
    end

    def clean(retention, now_ms)
      @lock.synchronize { @log.clean(bytes: retention["bytes"], older_than: retention["ms"] && now_ms - retention["ms"], committed: @committed) }
    end

    # Yields a queue in which something arrives when there may be news.
    def waiting(kind, bell = Queue.new)
      @lock.synchronize { @waiting[kind] << bell }
      yield bell
    ensure
      @lock.synchronize { @waiting[kind].delete(bell) }
    end

    def describe
      @lock.synchronize do
        { "topic" => @topic, "partition" => @index, "leads" => leader?, "epoch" => @epoch, "start" => @log.start_offset, "end" => @log.end_offset, "committed" => @committed, "size" => @log.size }
      end
    end

    # Yields all batches of the log and returns the epoch, for the coordinator.
    def read_all
      @lock.synchronize do
        lead!
        offset = @log.start_offset
        while offset < @log.end_offset
          Batch.each(@log.read(offset, 1 << 20)) do |bytes, info|
            yield bytes, info
            offset = info.next_offset
          end
        end
        @epoch
      end
    end

    def close = @lock.synchronize { @log.close }

    private

    def lead! = leader? || raise(Refused, "not_leader")
    def wake(kind) = @waiting[kind].each { |bell| bell << true }

    # With fewer copies than wanted nothing is committed, whoever asks. So
    # "committed" always means: on at least min_isr machines.
    def commit
      return unless leader? && @isr.size >= @min_isr

      ends = (@isr | @joining.to_a).map { |id| id == @me ? @log.end_offset : @copies[id][:end] || 0 }
      return unless ends.min > @committed

      @committed = ends.min
      wake(:commit)
    end
  end
end
