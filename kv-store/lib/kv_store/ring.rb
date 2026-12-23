module KvStore
  # Consistent hashing. Every node stands at 128 places on a circle. A partition
  # belongs to the first nodes you meet when walking on from it.
  #
  # With `hash % number_of_nodes`, going from 4 to 5 nodes would move 80% of all
  # keys. Here only the parts next to the new node's places move: 20%.
  # 128 places instead of one, because one random place each is very unfair, and
  # because the work of a dead node is then spread over all others.
  class Ring
    PLACES = 128

    attr_reader :nodes

    def initialize(nodes)
      @nodes = nodes.sort
      places = @nodes.flat_map { |node| PLACES.times.map { |i| [ Position.hash("#{node}##{i}"), node ] } }.sort
      @walks = Array.new(Position::PARTITIONS) do |partition|
        start = places.bsearch_index { |place, _| place >= Position.edge(partition * Position::BUCKETS) } || 0
        places.rotate(start).map(&:last).uniq
      end
    end

    # All nodes, starting with those responsible for the partition.
    def walk(partition) = @walks[partition]
    def owners(partition, n) = walk(partition).first(n)
  end
end
