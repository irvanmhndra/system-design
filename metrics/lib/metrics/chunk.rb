module Metrics
  # Up to 120 samples of one series in very few bits, as in Facebook's Gorilla. A sample
  # is a time and a value, 16 bytes. Two things make most of it unnecessary:
  #
  #   times   come every 15 seconds, so the distance between two is nearly always the
  #           same as before: one bit
  #   values  are often the same as before: one bit. Otherwise XOR with the one before
  #           leaves zeros at both ends, and only the middle is written
  class Chunk
    FULL = 120
    # Difference of two distances: a prefix, and how many bits follow it.
    SIZES = [ [ "10", 7 ], [ "110", 9 ], [ "1110", 12 ], [ "1111", 64 ] ].freeze

    attr_reader :count, :first, :last

    def initialize
      @bits = +""
      @count, @distance = 0, 0
      @leading, @length = nil, nil
    end

    def full? = @count >= FULL
    def bytesize = (@bits.size + 7) / 8

    def add(time, value)
      word = [ value ].pack("G").unpack1("Q>")
      if @count.zero?
        @bits << bits(time, 64) << bits(word, 64)
        @first = time
      else
        distance = time - @last
        add_time(distance - @distance)
        add_value(word ^ @word)
        @distance = distance
      end
      @last, @word = time, word
      @count += 1
    end

    def samples = self.class.decode(@bits, @count)

    # Zeros at the end fill up the last byte; the count says where to stop.
    def to_s = [ @bits ].pack("B*")
    def self.load(bytes, count) = decode(bytes.unpack1("B*"), count)

    def self.decode(bits, count)
      return [] if count.zero?

      at = 0
      take = lambda do |size|
        at += size
        bits[at - size, size].to_i(2)
      end
      time, word, distance, leading, length = take.(64), take.(64), 0, nil, nil
      samples = [ [ time, float(word) ] ]
      (count - 1).times do
        if take.(1) == 1
          size = SIZES[[ 0, 1, 2 ].find { take.(1).zero? } || 3][1]
          number = take.(size)
          distance += number >= 1 << (size - 1) ? number - (1 << size) : number
        end
        time += distance
        if take.(1) == 1
          leading, length = take.(5), take.(6) + 1 if take.(1) == 1
          word ^= take.(length) << 64 - leading - length
        end
        samples << [ time, float(word) ]
      end
      samples
    end

    def self.float(word) = [ word ].pack("Q>").unpack1("G")

    private

    def bits(number, size) = (number & (1 << size) - 1).to_s(2).rjust(size, "0")

    def add_time(change)
      return @bits << "0" if change.zero?

      prefix, size = SIZES.find { |_, size| change.between?(-(1 << size - 1), (1 << size - 1) - 1) }
      @bits << prefix << bits(change, size)
    end

    def add_value(xor)
      return @bits << "0" if xor.zero?

      leading = [ 64 - xor.bit_length, 31 ].min
      trailing = (xor & -xor).bit_length - 1
      # Does it fit where the last one was? Then we needn't say where it is.
      if @leading && leading >= @leading && trailing >= 64 - @leading - @length
        @bits << "10"
      else
        @leading, @length = leading, 64 - leading - trailing
        @bits << "11" << bits(@leading, 5) << bits(@length - 1, 6)
      end
      @bits << bits(xor >> 64 - @leading - @length, @length)
    end
  end
end
