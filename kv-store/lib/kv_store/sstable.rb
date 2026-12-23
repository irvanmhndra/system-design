module KvStore
  # "Sorted string table": a file with entries ordered by key that is written
  # once and never changed.
  #
  #   block | block | ... | index | bloom filter | footer
  #
  # The index has the first key of every block (about 4 KB) and stays in memory.
  # Finding a key: ask the bloom filter, pick the block, read only that block.
  class SSTable
    class Corrupt < StandardError; end

    BLOCK_BYTES = 4096
    FOOTER = "Q>NNNNa4".freeze
    FOOTER_BYTES = 28
    MAGIC = "KVS1".freeze

    attr_reader :path, :count, :bytes

    # `entries` yields key and value in key order.
    def self.write(path, entries)
      keys = []
      index = "".b
      offset = 0
      temporary = "#{path}.tmp"
      File.open(temporary, "wb") do |file|
        block = "".b
        first_key = nil
        finish_block = lambda do
          index << Entry.dump(first_key, [ offset, block.bytesize, Zlib.crc32(block) ].pack("Q>NN"))
          file.write(block)
          offset += block.bytesize
          block = "".b
          first_key = nil
        end
        entries.each do |key, value|
          first_key ||= key
          keys << key
          block << Entry.dump(key, value)
          finish_block.call if block.bytesize >= BLOCK_BYTES
        end
        finish_block.call if first_key
        bloom = BloomFilter.for(keys).bytes
        file.write(index, bloom)
        file.write([ offset, index.bytesize, bloom.bytesize, keys.size, Zlib.crc32(index + bloom), MAGIC ].pack(FOOTER))
        file.fsync
      end
      File.rename(temporary, path)
      new(path)
    end

    def initialize(path)
      @path = path
      @file = File.open(path, "rb")
      @bytes = @file.size
      raise Corrupt, path if @bytes < FOOTER_BYTES

      offset, index_size, bloom_size, @count, checksum, magic = @file.pread(FOOTER_BYTES, @bytes - FOOTER_BYTES).unpack(FOOTER)
      raise Corrupt, path unless magic == MAGIC && offset + index_size + bloom_size + FOOTER_BYTES == @bytes

      meta = @file.pread(index_size + bloom_size, offset)
      raise Corrupt, path unless Zlib.crc32(meta) == checksum

      @index = Entry.each(meta.byteslice(0, index_size)).map { |key, value| [ key, *value.unpack("Q>NN") ] }
      @bloom = BloomFilter.new(meta.byteslice(index_size, bloom_size))
    end

    # Returns [value], [nil] if the key was removed, or nil if it isn't here.
    def get(key)
      return unless @bloom.maybe?(key)

      number = block_for(key) or return
      Entry.each(block(number)) { |found, value| return [ value ] if found == key }
      nil
    end

    # Entries with from <= key < to, in order.
    def each(from = nil, to = nil)
      return enum_for(:each, from, to) unless block_given?

      ((from && block_for(from)) || 0).upto(@index.size - 1) do |number|
        Entry.each(block(number)) do |key, value|
          next if from && key < from
          return if to && key >= to

          yield key, value
        end
      end
    end

    private

    # The last block that starts at or before the key.
    def block_for(key)
      after = @index.bsearch_index { |first_key, *| first_key > key } || @index.size
      after - 1 if after > 0
    end

    def block(number)
      _, offset, size, checksum = @index[number]
      bytes = @file.pread(size, offset)
      raise Corrupt, "#{path}, block #{number}" unless Zlib.crc32(bytes) == checksum

      bytes
    end
  end
end
