module MiniKafka
  # Decides who leads. One process with one file. Without it messages still flow;
  # only the next failure has to wait until it is back.
  class Controller
    def initialize(dir, port:, session: 3.0)
      FileUtils.mkdir_p(dir)
      @lock_file = File.open(File.join(dir, "lock"), "w")
      raise "another controller uses #{dir}" unless @lock_file.flock(File::LOCK_EX | File::LOCK_NB)

      @path = File.join(dir, "state.json")
      @state = State.new(File.exist?(@path) ? JSON.parse(File.read(@path)) : nil, now: MiniKafka.now, session:)
      @saved = @state.data["version"]
      @lock = Monitor.new
      @news = @lock.new_cond
      @server = Server.new(port) { |request, _| answer(request) }
      @thread = Thread.new do
        until @closed
          decide { @state.tick(MiniKafka.now) }
          sleep 0.1
        end
      end
    end

    def port = @server.port

    def close
      @closed = true
      @thread.join
      @server.close
      @lock_file.close
    end

    private

    # Nobody hears about a decision before it is on the disk. After a restart the
    # same epoch could go to somebody else otherwise.
    def decide
      @lock.synchronize do
        result = yield
        if @state.data["version"] != @saved
          File.open("#{@path}.new", "w", 0o600) do |file|
            file.write(JSON.generate(@state.data))
            file.flush
            file.fsync
          end
          File.rename("#{@path}.new", @path)
          File.open(File.dirname(@path), &:fsync)
          @saved = @state.data["version"]
          @news.broadcast
        end
        result
      end
    rescue SystemCallError => e
      warn "controller stops: #{e.message}"
      exit!(1)
    end

    def answer(request)
      case request["api"]
      when "heartbeat"
        decide { @state.seen(*request.values_at("broker", "incarnation", "host", "port"), MiniKafka.now) }
        news(request["version"], request["wait"])
      when "alter_isr" then decide { copy(@state.alter_isr(request["broker"], request["wish"])) }
      when "create_topic"
        decide { @state.create_topic(request["topic"], partitions: request["partitions"], replicas: request["replicas"] || 3, min_isr: request["min_isr"], retention: request["retention"] || {}) }
        {}
      else raise Refused, "unknown_api"
      end
    end

    # A broker's heartbeat waits here for a moment, so it hears of a new leader at once.
    def news(version, wait)
      @lock.synchronize do
        @news.wait(wait.clamp(0, 1)) if @state.data["version"] == version
        @state.data["version"] == version ? {} : { "metadata" => copy(@state.data) }
      end
    end

    def copy(data) = JSON.parse(JSON.generate(data))
  end
end
