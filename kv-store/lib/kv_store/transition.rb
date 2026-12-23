module KvStore
  # Joining and leaving without a moment in which a read misses something:
  #
  # 1. Everyone learns about it. From now on, writes also go to the new owner.
  # 2. The old data is copied.
  # 3. Only then does the new owner answer reads.
  class Transition
    def initialize(node, clock:)
      @node = node
      @clock = clock
      @copied = Hash.new { |hash, partition| hash[partition] = [] }
    end

    def step
      status = @node.membership.status
      return @since = nil unless %w[joining leaving].include?(status)

      # Until the news has reached everyone, some node may still write to the old
      # owners only. Copying before that could miss such a write.
      @since ||= @clock.call
      return if @clock.call - @since < @node.config.settle

      done = status == "joining" ? fetch : push
      @node.membership.set_status(@node.id, status == "joining" ? "normal" : "left") if done
    end

    private

    # A write is on at least W owners. Copying from N - W + 1 of them meets each
    # write at least once, even when one owner is down.
    def fetch
      members = @node.membership
      mine = Position::PARTITIONS.times.select { |partition| members.pending(partition).include?(@node.id) }
      sources = mine.to_h { |partition| [ partition, members.owners(partition) ] }

      sources.values.flatten.uniq.each do |peer|
        partitions = mine.select { |partition| sources[partition].include?(peer) && !@copied[partition].include?(peer) }
        @node.repair.sync(peer, partitions)
        partitions.each { |partition| @copied[partition] << peer }
      rescue Unreachable
        next
      end
      needed = @node.config.n - @node.config.w + 1
      mine.all? { |partition| (@copied[partition] & sources[partition]).size >= [ needed, sources[partition].size ].min }
    end

    def push
      members = @node.membership
      partitions = Position::PARTITIONS.times.select { |partition| members.owners(partition).include?(@node.id) }
      partitions.flat_map { |partition| members.pending(partition) }.uniq.each do |peer|
        @node.repair.sync(peer, partitions.select { |partition| members.pending(partition).include?(peer) })
      end
      true
    rescue Unreachable
      false
    end
  end
end
