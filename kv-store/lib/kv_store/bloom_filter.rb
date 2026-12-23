module KvStore
  # Answers "is this key in the table?" with "no" or "maybe". A "no" is always
  # right, so most tables that don't have the key are never read from disk.
  # 10 bits per key and 7 probes are wrong about 1% of the time.
  class BloomFilter
    BITS_PER_KEY = 10
    PROBES = 7

    attr_reader :bytes

    def self.for(keys)
      size = [ (keys.size * BITS_PER_KEY / 8.0).ceil, 8 ].max
      new("\0".b * size).tap { |filter| keys.each { |key| filter.add(key) } }
    end

    def initialize(bytes)
      @bytes = bytes
    end

    def add(key)
      each_bit(key) { |byte, mask| @bytes.setbyte(byte, @bytes.getbyte(byte) | mask) }
    end

    def maybe?(key)
      each_bit(key) { |byte, mask| return false if @bytes.getbyte(byte) & mask == 0 }
      true
    end

    private

    # Two real hashes are enough: the other probes are combinations of them.
    def each_bit(key)
      first, second = Digest::MD5.digest(key).unpack("Q>Q>")
      PROBES.times do |i|
        bit = (first + i * second) % (@bytes.bytesize * 8)
        yield bit / 8, 1 << (bit % 8)
      end
    end
  end
end
