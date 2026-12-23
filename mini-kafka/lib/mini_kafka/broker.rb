module MiniKafka
  # Keeps copies of partitions. For some it is the leader, for others it fetches
  # from the leader; the controller says which.
  class Broker
    DEFAULTS = { lag: 2.0, session: 3.0, segment_bytes: 8 << 20 }.freeze
    NAME = /\A[\w.:-]{1,100}\z/

    attr_reader :id

    def initialize(id, dir, port:, controller:, on_failure: ->(_) { exit!(1) }, **settings)
      @id = id
      @dir = dir
      @settings = DEFAULTS.merge(settings)
      @on_failure = on_failure
      FileUtils.mkdir_p(dir)
      @lock_file = File.open(File.join(dir, "lock"), "w")
      raise "another broker uses #{dir}" unless @lock_file.flock(File::LOCK_EX | File::LOCK_NB)

      @incarnation = SecureRandom.hex(8)
      @metadata = { "version" => -1, "brokers" => {}, "topics" => {} }
      @partitions = {}
      @coordinators = {}
      @lock = Monitor.new
      @fetchers = {}
      # Also those that nobody asks for yet: damage should be found now.
      Dir.children(dir).each { |name| name.match(/\A(.+)-(\d+)\z/) { |match| copy(match[1], match[2].to_i) } }
      @heart, @admin = Array.new(2) { Line.new("127.0.0.1", controller) }
      @server = Server.new(port) { |request, body| answer(request, body) }
      @threads = [ background { beat }, background { keep_isr } ]
    end

    def port = @server.port

    def close
      @closed = true
      @server.close
      (@threads + @lock.synchronize { @fetchers.values }).each(&:join)
      [ @heart, @admin ].each(&:close)
      @partitions.each_value(&:close)
      @lock_file.close
    end

    private

    def background
      Thread.new do
        until @closed
          begin
            yield
          rescue Refused, *Connection::FAILURES
            sleep 0.1
          end
        end
      rescue StandardError => e
        fail!(e)
      end
    end

    # The disk is full or broken, or there is a bug. Others have copies: better they
    # take over now.
    def fail!(error)
      warn "broker #{@id} stops: #{error.class}: #{error.message}", error.backtrace.to_a.first(4)
      @on_failure.call(error)
    end

    def copy(topic, index)
      @lock.synchronize { @partitions[[ topic, index ]] ||= Partition.new(topic, index, @id, Log.new(File.join(@dir, "#{topic}-#{index}"), segment_bytes: @settings[:segment_bytes])) }
    end

    def beat
      answer, = @heart.call({ "api" => "heartbeat", "broker" => @id, "incarnation" => @incarnation, "host" => "127.0.0.1", "port" => port, "version" => @metadata["version"], "wait" => 0.5 })
      return unless (metadata = answer["metadata"])

      metadata["topics"].each do |topic, settings|
        settings["partitions"].each_with_index do |state, index|
          copy(topic, index).update(state, settings["min_isr"], MiniKafka.now) if state["replicas"].include?(@id)
        end
      end
      @metadata = metadata
      metadata["brokers"].each_key { |other| fetch_from(other.to_i) unless other.to_i == @id }
    end

    # One thread for each other broker, for everything that it leads and I copy.
    def fetch_from(other)
      @lock.synchronize do
        @fetchers[other] ||= begin
          line = nil
          address = nil
          background do
            asked = @lock.synchronize { @partitions.values }.filter_map { |one| (question = one.question) && one.leader == other && [ one, question ] }
            next sleep(0.05) if asked.empty?

            now_at = @metadata["brokers"][other.to_s].values_at("host", "port")
            if now_at != address
              line&.close
              line = Line.new(*address = now_at)
            end
            answer, body = line.call({ "api" => "fetch", "replica" => @id, "wait_ms" => 250, "max_bytes" => 2 << 20,
                                       "partitions" => asked.map { |one, question| question.merge("topic" => one.topic, "partition" => one.index) } })
            at = 0
            asked.zip(answer["partitions"]) do |(one, question), found|
              size = found["size"].to_i
              one.follow(question["epoch"], found.merge("bytes" => body.byteslice(at, size))) unless found["error"]
              at += size
            end
            sleep 0.05 if answer["partitions"].all? { |found| found["error"] } # one of us hasn't heard the news
          rescue Batch::Corrupt => e
            warn "broker #{@id}: from #{other}: #{e.message}"
            sleep 0.5
          end
        end
      end
    end

    def keep_isr
      sleep 0.2
      now = MiniKafka.now
      @lock.synchronize { @partitions.values }.each do |one|
        settings = @metadata["topics"][one.topic] or next
        one.clean(settings["retention"], (Time.now.to_f * 1000).to_i)
        wish = one.isr_wish(now, @settings[:lag]) or next
        state, = @admin.call({ "api" => "alter_isr", "broker" => @id, "wish" => wish })
        one.update(state, settings["min_isr"], MiniKafka.now)
      end
    end

    def answer(request, body)
      case request["api"]
      when "metadata" then @metadata
      when "produce" then produce(request, body)
      when "fetch" then fetch(request)
      when "describe" then { "broker" => @id, "partitions" => @lock.synchronize { @partitions.values }.map(&:describe) }
      when "create_topic" then @admin.call(request)[0]
      when "coordinator" then ensure_offsets && {}
      when "group_heartbeat"
        group, member = names(request)
        partitions = request["topics"].flat_map { |topic| Array.new(@metadata["topics"].dig(topic, "partitions")&.size || 0) { |i| [ topic, i ] } }
        { "assigned" => coordinator(group).heartbeat(group, member, request["beat"], request["topics"], request["owned"], partitions), "session" => @settings[:session] }
      when "group_leave"
        group, member = names(request)
        coordinator(group).leave(group, member)
        {}
      when "group_commit"
        group, member = names(request)
        raise Refused, "invalid" unless request["offsets"].all? { |topic, partition, offset| topic.is_a?(String) && partition.is_a?(Integer) && offset.is_a?(Integer) && offset >= 0 }

        coordinator(group).commit(group, member, request["offsets"], 2) if request["offsets"].any?
        {}
      when "group_offsets" then { "offsets" => coordinator(names(request).first).offsets(request["group"]) }
      when "groups" then { "groups" => my_offset_partitions.flat_map { |one| coordinator_of(one).describe } }
      else raise Refused, "unknown_api"
      end
    rescue SystemCallError => e
      fail!(e)
      raise
    end

    def partition(topic, index) = @lock.synchronize { @partitions[[ topic, index ]] } || raise(Refused, @metadata["topics"].key?(topic) ? "not_leader" : "unknown_topic")

    def produce(request, body)
      one = partition(request["topic"], request["partition"])
      raise Refused.new("invalid", "this topic is ours") if one.topic == OFFSETS

      all = request["acks"] != 1
      base, epoch = one.produce(body, all:)
      one.wait_committed(base + Batch.info(body).count, epoch, MiniKafka.now + request["timeout_ms"].clamp(0, 30_000) / 1000.0) if all
      { "offset" => base }
    end

    # Waits for a moment when there is nothing. Asking again and again would cost
    # both sides more.
    def fetch(request)
      deadline = MiniKafka.now + request["wait_ms"].clamp(0, 5000) / 1000.0
      bell = Queue.new
      partitions = request["partitions"].map { |one| partition(one["topic"], one["partition"]) rescue nil }
      listening(partitions.compact, request["replica"] ? :append : :commit, bell) do
        loop do
          bell.clear
          body = "".b
          found = request["partitions"].zip(partitions).map do |asked, one|
            left = request["max_bytes"].clamp(1, 4 << 20) - body.bytesize
            left.positive? ? look(request["replica"], asked, one, left, body) : { "size" => 0, "skipped" => true }
          rescue Refused => e
            { "error" => e.code }
          end
          return [ { "partitions" => found }, body ] if found.any? { |one| one["error"] || one["size"].nil? || one["size"].positive? } || (left = deadline - MiniKafka.now) <= 0

          bell.pop(timeout: left)
        end
      end
    end

    def look(replica, asked, one, max, body)
      raise Refused, "not_leader" if one.nil?

      if replica
        answer = one.read_as_follower(replica, *asked.values_at("offset", "epoch", "last_epoch"), max, MiniKafka.now)
        bytes = answer.delete("bytes") or return answer
      else
        answer = one.describe.slice("start", "committed")
        bytes = one.read(asked["offset"], max)
      end
      body << bytes
      answer.merge("size" => bytes.bytesize)
    end

    def listening(partitions, kind, bell, &block)
      return yield if partitions.empty?

      partitions[0].waiting(kind, bell) { listening(partitions.drop(1), kind, bell, &block) }
    end

    # --- consumer groups

    def names(request)
      request.values_at("group", "member").each { |name| raise Refused, "invalid" unless name.nil? || name.to_s.match?(NAME) }
    end

    def ensure_offsets
      return true if @metadata["topics"].key?(OFFSETS)

      alive = @metadata["brokers"].count { |_, one| one["alive"] }
      @admin.call({ "api" => "create_topic", "topic" => OFFSETS, "partitions" => 4, "replicas" => alive.clamp(1, 3) })
      true
    rescue Refused => e
      raise unless e.code == "topic_exists"
    end

    def coordinator(group)
      count = @metadata["topics"].dig(OFFSETS, "partitions")&.size or raise Refused, "not_leader"
      coordinator_of(partition(OFFSETS, Zlib.crc32(group) % count))
    end

    def coordinator_of(one)
      raise Refused, "not_leader" unless one.leader?

      @lock.synchronize do
        known = @coordinators[one.index]
        next known if known && known.epoch == one.epoch

        @coordinators[one.index] = Coordinator.new(one, session: @settings[:session])
      end
    end

    def my_offset_partitions = @lock.synchronize { @partitions.values }.select { |one| one.topic == OFFSETS && one.leader? }
  end
end
