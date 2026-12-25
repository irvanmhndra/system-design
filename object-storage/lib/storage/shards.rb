module Storage
  # Between stripes and nodes: spreads the 6 shards, collects any 4 of them.
  class Shards
    attr_reader :nodes, :erasure

    # nodes: { name => node }. enough: how many shards must be on disks before we say
    # "saved". 4 would do for reading, but then the next broken disk loses data.
    def initialize(nodes, erasure: Erasure.new, enough: erasure.data + 1)
      raise Invalid, "#{erasure.total} nodes at least" if nodes.size < erasure.total

      @nodes, @erasure, @enough = nodes, erasure, enough
    end

    def new_ids = Array.new(erasure.total) { SecureRandom.bytes(16) }
    def choose(count = erasure.total, besides: []) = (nodes.keys - besides).sample(count)

    def write(bytes, ids, names)
      saved = in_parallel(erasure.encode(bytes).each_with_index.to_a) do |piece, index|
        nodes.fetch(names[index]).put(ids[index], piece)
        true
      rescue Unavailable, Corrupt
        false
      end
      raise Unavailable, "only #{saved.count(true)} of #{saved.size} shards were saved" if saved.count(true) < @enough
    end

    def read(stripe) = erasure.decode(collect(stripe), stripe.size)

    # Asks as many as are needed, the data itself first: then nothing has to be
    # calculated. For each one that fails, the next.
    def collect(stripe, besides: [])
      waiting = (0...erasure.total).to_a - besides
      pieces = {}
      until pieces.size == erasure.data
        asked = waiting.shift(erasure.data - pieces.size)
        raise Unavailable, "only #{pieces.size} of #{erasure.data} shards can be read" if asked.empty?

        in_parallel(asked) { |index| [ index, fetch(stripe, index) ] }.each { |index, piece| pieces[index] = piece if piece }
      end
      pieces
    end

    private

    def fetch(stripe, index)
      nodes[stripe.nodes[index]]&.get(stripe.ids[index])
    rescue NotFound, Corrupt, Unavailable
      nil
    end

    def in_parallel(items, &work) = items.map { |item| Thread.new { work.call(*item) } }.map(&:value)
  end
end
