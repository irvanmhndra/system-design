module MiniKafka
  # What a client knows about the brokers. Any of them can tell everything.
  class Cluster
    AGAIN = %w[not_leader not_enough_replicas timeout unknown_topic old_epoch].freeze # it gets better, or somebody else knows

    # addresses: "127.0.0.1:8151,127.0.0.1:8152"
    def initialize(addresses)
      @first = addresses.split(",").map { |address| address.split(":").then { |host, port| [ host, port.to_i ] } }
      @lock = Mutex.new
      @metadata = nil
    end

    def metadata(fresh: false)
      @lock.synchronize { @metadata = nil if fresh }
      @metadata || load
    end

    def partitions(topic) = metadata["topics"].dig(topic, "partitions")
    def address(broker) = metadata["brokers"].fetch(broker.to_s).values_at("host", "port")

    def leader(topic, index)
      one = (partitions(topic) || partitions_again(topic)) or raise Refused, "unknown_topic"
      one[index]&.fetch("leader") or raise Refused, "not_leader"
    end

    # A single question to any broker.
    def any(request)
      error = nil
      known = (@metadata ? @metadata["brokers"].values.select { |one| one["alive"] }.map { |one| one.values_at("host", "port") } : [])
      (known.shuffle | @first.shuffle).each do |host, port|
        connection = Connection.new(host, port, timeout: 1)
        return connection.call(request)[0]
      rescue *Connection::FAILURES => e
        error = e
      ensure
        connection&.close
      end
      raise error
    end

    def create_topic(topic, partitions:, **settings)
      any({ "api" => "create_topic", "topic" => topic, "partitions" => partitions, **settings.transform_keys(&:to_s) })
      give_up_at = MiniKafka.now + 5
      sleep 0.05 until partitions_again(topic) || MiniKafka.now > give_up_at
    end

    private

    def partitions_again(topic) = metadata(fresh: true)["topics"].dig(topic, "partitions")

    def load
      # A broker that was just born knows nothing yet; ask another.
      found = nil
      5.times do
        found = any({ "api" => "metadata" })
        break if found["version"] >= 0

        sleep 0.05
      end
      @lock.synchronize { @metadata = found }
    end
  end
end
