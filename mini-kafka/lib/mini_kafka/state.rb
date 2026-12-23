module MiniKafka
  # What the controller knows and decides: which brokers live, who leads what. Only
  # the rules, no network and no clock, so that a test can play years of failures.
  class State
    attr_reader :data

    def initialize(data = nil, now: 0, session: 3.0)
      @data = data || { "version" => 0, "brokers" => {}, "topics" => {} }
      @session = session
      # After a restart nobody is dead yet, they just haven't had a chance to say so.
      @seen = @data["brokers"].keys.to_h { |id| [ id.to_i, now ] }
      @since = @seen.dup
      @ticked = now
    end

    def alive?(id) = @data["brokers"].dig(id.to_s, "alive") == true
    def partition(topic, index) = @data["topics"].dig(topic, "partitions", index)

    def seen(id, incarnation, host, port, now)
      @seen[id] = now
      known = @data["brokers"][id.to_s]
      return if known == { "host" => host, "port" => port, "incarnation" => incarnation, "alive" => true }

      # Dead and back before anybody noticed. If the machine lost its power, it can have
      # fewer records than it said, so it must catch up like any other.
      dead(id) if known && known["incarnation"] != incarnation
      @data["brokers"][id.to_s] = { "host" => host, "port" => port, "incarnation" => incarnation, "alive" => true }
      @since[id] = now
      changed
      each_partition { |one| elect(one) if one["leader"].nil? }
    end

    def tick(now)
      # If I was the one who slept, nobody else can be blamed.
      @seen.transform_values! { now } if now - @ticked > @session / 3
      @ticked = now
      @seen.each { |id, at| dead(id) if alive?(id) && now - at > @session }
      each_partition do |one|
        first = one["replicas"].first
        # After failures one broker would lead everything. Back to the first of the list.
        lead(one, first) if one["leader"] && one["leader"] != first && one["isr"].include?(first) && alive?(first) && now - @since[first] > @session
      end
    end

    # A leader asks. It gets the state as it is now in any case.
    def alter_isr(broker, wish)
      one = partition(wish["topic"], wish["partition"]) or raise Refused, "unknown_topic"
      return one if one["leader"] != broker || one["epoch"] != wish["epoch"] || one["version"] != wish["version"]

      isr = one["replicas"] & wish["isr"]
      # Refused or not, the version goes up: an older question that is still on its
      # way can't do anything any more.
      bump(one)
      one["isr"] = isr if isr.include?(broker) && (isr - one["isr"]).all? { |id| alive?(id) }
      one
    end

    def create_topic(name, partitions:, replicas: 3, min_isr: nil, retention: {})
      raise Refused.new("invalid", "a name is 1 to 100 letters, digits, . _ or -") unless name.is_a?(String) && name.match?(/\A(?!\.+\z)[\w.-]{1,100}\z/)
      raise Refused, "topic_exists" if @data["topics"].key?(name)
      raise Refused.new("invalid", "1 to 100 partitions") unless partitions.is_a?(Integer) && partitions.between?(1, 100)

      ids = @data["brokers"].keys.map(&:to_i).select { |id| alive?(id) }.sort
      raise Refused.new("invalid", "#{ids.size} brokers are there, #{replicas.inspect} needed") unless replicas.is_a?(Integer) && replicas.between?(1, ids.size)

      min_isr ||= replicas > 2 ? 2 : 1
      raise Refused.new("invalid", "min_isr must be 1 to #{replicas}") unless min_isr.is_a?(Integer) && min_isr.between?(1, replicas)
      unless retention.is_a?(Hash) && (retention.keys - %w[bytes ms]).empty? && retention.values.all? { |value| value.nil? || (value.is_a?(Integer) && value.positive?) }
        raise Refused.new("invalid", "retention is bytes and ms")
      end

      @data["topics"][name] = {
        "min_isr" => min_isr, "retention" => retention,
        "partitions" => Array.new(partitions) do |i|
          copies = ids.rotate(Zlib.crc32(name) + i).first(replicas)
          { "leader" => copies.first, "epoch" => 0, "version" => 0, "isr" => copies, "replicas" => copies }
        end
      }
      changed
    end

    private

    def changed = @data["version"] += 1
    def each_partition(&) = @data["topics"].each_value { |topic| topic["partitions"].each(&) }

    def bump(one)
      one["version"] += 1
      changed
    end

    def lead(one, id)
      one["leader"] = id
      one["epoch"] += 1
      bump(one)
    end

    # Only somebody in sync. If none of them lives, the partition waits: any other
    # leader would have forgotten what others were told is safe.
    def elect(one)
      id = one["replicas"].find { |replica| one["isr"].include?(replica) && alive?(replica) }
      lead(one, id) if id || one["leader"]
    end

    def dead(id)
      return unless alive?(id)

      @data["brokers"][id.to_s]["alive"] = false
      changed
      each_partition do |one|
        next unless one["isr"].include?(id)

        if one["isr"] != [ id ] # the last one stays: it is the only one that has everything
          one["isr"] -= [ id ]
          bump(one)
        end
        elect(one) if one["leader"] == id
      end
    end
  end
end
