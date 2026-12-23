module KvStore
  # A Merkle tree over everything a node has: partition > bucket > key. Two nodes
  # compare it from the top, and go down only where they differ. Equal partitions
  # cost 8 bytes, no matter how many keys are in there.
  #
  # A bucket is the XOR of its keys' digests. XOR can be undone, so a write updates
  # one number instead of reading the bucket again. (That's fine between nodes that
  # trust each other. Against someone who cheats, it isn't.)
  class HashTree
    def initialize
      @buckets = Array.new(Position::PARTITIONS) { Array.new(Position::BUCKETS, 0) }
      @keys = Array.new(Position::PARTITIONS, 0)
    end

    # `before` and `after` are records, or nil when there is none.
    def change(key, before, after)
      partition = Position.partition(key)
      bucket = Position.bucket(key)
      @buckets[partition][bucket] ^= self.class.digest(key, before) if before
      @buckets[partition][bucket] ^= self.class.digest(key, after) if after
      @keys[partition] += (after ? 1 : 0) - (before ? 1 : 0)
    end

    def buckets(partition) = @buckets[partition].dup
    def root(partition) = Digest::SHA256.digest(@buckets[partition].pack("Q>*")).unpack1("Q>")
    def keys(partition = nil) = partition ? @keys[partition] : @keys.sum

    # The key is part of it. Otherwise the same change to two keys would cancel out.
    def self.digest(key, record)
      Digest::SHA256.digest(key.b + [ record.digest ].pack("Q>")).unpack1("Q>")
    end
  end
end
