module KvStore
  # Anti-entropy: finds and fixes differences that nobody noticed, for example in
  # keys that are never read, or after a disk was replaced.
  class Repair
    BATCH = 100

    def initialize(node)
      @node = node
    end

    # Compares with one random node that has some of the same partitions.
    def step
      peer = @node.membership.others.select { |id| @node.membership.available?(id) }.sample or return 0

      shared = Position::PARTITIONS.times.select { |partition| [ @node.id, peer ].all? { |id| @node.keeps?(partition, id) } }
      shared.any? ? sync(peer, shared) : 0
    rescue Unreachable
      0 # someone else next time
    end

    # Afterwards both nodes have everything either of them had. Returns how many
    # keys were different.
    def sync(peer, partitions)
      theirs = @node.ask(peer, "roots", "partitions" => partitions)
      different = partitions.zip(theirs).filter_map { |partition, root| partition if root != @node.tree.root(partition) }
      return 0 if different.empty?

      theirs = @node.ask(peer, "buckets", "partitions" => different)
      buckets = different.zip(theirs).flat_map do |partition, list|
        mine = @node.tree.buckets(partition)
        Position::BUCKETS.times.select { |bucket| mine[bucket] != list[bucket] }.map { |bucket| [ partition, bucket ] }
      end

      buckets.sum do |partition, bucket|
        mine = @node.digests(partition, bucket)
        theirs = @node.ask(peer, "digests", "partition" => partition, "bucket" => bucket)
        keys = (mine.keys | theirs.keys).reject { |key| mine[key] == theirs[key] }
        keys.each_slice(BATCH) do |batch|
          records = batch.to_h { |key| [ key, @node.record(key).to_h_list ] }
          @node.merge_all(@node.ask(peer, "exchange", "records" => records))
        end
        keys.size
      end
    end
  end
end
