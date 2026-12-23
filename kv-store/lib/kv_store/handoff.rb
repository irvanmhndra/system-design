module KvStore
  # Gives keys back to the nodes they belong to. A node has keys that aren't its
  # own for two reasons, and the cure is the same:
  # - it stepped in for a node that was down ("hinted handoff");
  # - a new node took over some of its partitions.
  class Handoff
    BATCH = 100

    def initialize(node)
      @node = node
    end

    # Returns how many keys were given away.
    def step
      Position::PARTITIONS.times.sum do |partition|
        next 0 if @node.tree.keys(partition) == 0 || @node.keeps?(partition)

        members = @node.membership
        owners = members.owners(partition) | members.pending(partition)
        next 0 if owners.empty? || !owners.all? { |id| members.available?(id) }

        give(partition, owners)
      end
    end

    private

    # Forget a key only when every owner has confirmed it, and it hasn't changed
    # in the meantime.
    def give(partition, owners)
      @node.each_record(partition).each_slice(BATCH).sum do |batch|
        records = batch.to_h { |key, record| [ key, record.to_h_list ] }
        owners.each { |id| @node.ask(id, "replicate", "records" => records) }
        @node.keeps?(partition) ? 0 : @node.forget(batch)
      end
    rescue Unreachable
      0 # next time
    end
  end
end
