module MiniKafka
  # Who in a consumer group reads which partitions. Only rules; the time comes from outside.
  #
  # The promise: a partition never belongs to two members. So a move has two steps.
  # The old one hears that it must let go, finishes its work, and says with
  # its next heartbeat that it did. Only then the new one gets it. Everybody else
  # goes on reading.
  class Group
    Member = Struct.new(:topics, :seen, :beat)

    attr_reader :owners

    # Members of before may still be reading, when the coordinator is new. They have
    # one session to say so.
    def initialize(now, session:)
      @session = session
      @ready_at = now + session
      @members = {}
      @owners = {} # [topic, partition] => member who has it
      @plan = {} # [topic, partition] => member who should have it
    end

    # owned: what the member says it has. Returns what it may have now.
    def heartbeat(id, beat, topics, owned, partitions, now)
      expire(now)
      member = @members[id] ||= Member.new(topics, now, 0)
      return assignment(id) if beat < member.beat # overtaken by a newer one

      member.topics = topics
      member.seen = now
      member.beat = beat
      @owners.delete_if { |one, owner| owner == id && !owned.include?(one) }
      (owned & partitions).each do |one|
        next if @owners[one]

        @owners[one] = @plan[one] = id # known from before; better it stays there
      end
      plan(partitions)
      @plan.each { |one, who| @owners[one] ||= id if who == id } if now >= @ready_at
      assignment(id)
    end

    def leave(id)
      @members.delete(id)
      @owners.delete_if { |_, owner| owner == id }
    end

    def owns?(id, one, now)
      expire(now)
      @owners[one] == id
    end

    def members(now)
      expire(now)
      @members.keys.to_h { |id| [ id, @owners.select { |_, owner| owner == id }.keys ] }
    end

    private

    def assignment(id) = @plan.filter_map { |one, who| one if who == id && @owners[one] == id }

    def expire(now)
      @members.select { |_, member| now - member.seen > @session }.each_key { |id| leave(id) }
    end

    # Everybody the same number, and as few moves as possible.
    def plan(partitions)
      @plan = partitions.to_h do |one|
        [ one, [ @plan[one], @owners[one] ].compact.find { |id| wants?(id, one) } ]
      end
      load = Hash.new(0).merge(@plan.values.compact.tally)
      give = lambda do |one, id|
        load[@plan[one]] -= 1 if @plan[one]
        load[id] += 1
        @plan[one] = id
      end
      least = ->(one) { @members.keys.select { |id| wants?(id, one) }.min_by { |id| load[id] } }
      @plan.each { |one, id| (free = least.(one)) && give.(one, free) if id.nil? }
      @plan.compact!
      while (one, = @plan.find { |candidate, id| load[id] - load[least.(candidate)] > 1 })
        give.(one, least.(one))
      end
    end

    def wants?(id, one) = @members[id]&.topics&.include?(one[0])
  end

  # The groups whose offsets are in one partition of __offsets. Whoever leads that
  # partition is their coordinator: when it dies, the next leader reads
  # everything back from the log.
  class Coordinator
    attr_reader :epoch

    def initialize(partition, session:)
      @partition = partition
      @session = session
      @lock = Mutex.new
      @groups = {}
      @offsets = Hash.new { |hash, group| hash[group] = {} }
      @epoch = partition.read_all { |bytes, _| Batch.records(bytes).each { |key, value| remember(key, value) } }
    end

    def heartbeat(name, member, beat, topics, owned, partitions)
      @lock.synchronize { group(name).heartbeat(member, beat, topics, owned, partitions, MiniKafka.now) }
    end

    def leave(name, member) = @lock.synchronize { group(name).leave(member) }

    # Who isn't the owner any more must not move the offset back.
    def commit(name, member, offsets, timeout)
      @lock.synchronize do
        lost = offsets.reject { |topic, partition, _| group(name).owns?(member, [ topic, partition ], MiniKafka.now) }
        raise Refused.new("not_yours", "#{lost.map { |one| one.first(2).join('-') }.join(', ')} not yours") if lost.any?
      end
      records = offsets.map { |topic, partition, offset| [ JSON.generate([ name, topic, partition ]), offset.to_s ] }
      base, epoch = @partition.produce(Batch.build(records), all: true)
      @partition.wait_committed(base + records.size, epoch, MiniKafka.now + timeout)
      @lock.synchronize { records.each { |key, value| remember(key, value) } }
    end

    def offsets(name) = @lock.synchronize { @offsets.key?(name) ? @offsets[name].map { |(topic, partition), offset| [ topic, partition, offset ] } : [] }

    def describe
      @lock.synchronize do
        (@groups.keys | @offsets.keys).map do |name|
          { "group" => name, "members" => @groups[name]&.members(MiniKafka.now) || {}, "offsets" => @offsets.fetch(name, {}).map { |one, offset| [ *one, offset ] } }
        end
      end
    end

    private

    def group(name) = @groups[name] ||= Group.new(MiniKafka.now, session: @session)

    def remember(key, value)
      name, topic, partition = JSON.parse(key)
      @offsets[name][[ topic, partition ]] = value.to_i
    end
  end
end
