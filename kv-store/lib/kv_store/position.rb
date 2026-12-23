module KvStore
  # Where a key lives. Its hash is a position on a circle; the first byte is the
  # partition (256), and the next four bits a bucket inside of it (16).
  #
  # On disk, keys are ordered by position. So "all keys of partition 7" is one
  # piece of every table, and moving or comparing a partition never reads the rest.
  module Position
    PARTITIONS = 256
    BUCKETS = 16

    module_function

    def hash(text) = Digest::SHA256.digest(text).byteslice(0, 8)
    def storage_key(key) = hash(key) + key.b
    def key(storage_key) = storage_key.byteslice(8..).force_encoding(Encoding::UTF_8)
    def partition(key) = hash(key).getbyte(0)
    def bucket(key) = hash(key).getbyte(1) >> 4

    # The storage keys of a partition, or of one bucket: from (included), to (not).
    def range(partition, bucket = nil)
      first = partition * BUCKETS + (bucket || 0)
      last = first + (bucket ? 1 : BUCKETS)
      [ edge(first), last == PARTITIONS * BUCKETS ? nil : edge(last) ]
    end

    def edge(number) = [ number << 4 ].pack("n")
  end
end
