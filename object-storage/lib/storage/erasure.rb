module Storage
  # Reed-Solomon: K pieces of data and M pieces made from them, and any K of the K + M
  # give the data back. Each extra piece is a sum of all data pieces, each multiplied
  # by another factor: M equations more, so M unknowns can be solved for.
  #
  # The numbers are bytes, so results must fit into a byte as well: GF(256), where
  # adding is XOR and multiplying goes through logarithms.
  class Erasure
    EXP = Array.new(510)
    LOG = Array.new(256)
    value = 1
    255.times do |power|
      EXP[power] = EXP[power + 255] = value
      LOG[value] = power
      value <<= 1
      value ^= 0x11d if value > 255
    end

    def self.multiply(a, b) = a.zero? || b.zero? ? 0 : EXP[LOG[a] + LOG[b]]
    def self.invert(a) = EXP[255 - LOG[a]]

    # Multiplies every byte of a string: String#tr with a table is written in C.
    BYTES = Array.new(256) { |byte| byte.chr.b.then { %w[\\ - ^].include?(it) ? "\\#{it}".b : it } }
    FROM = BYTES.join
    TABLES = Array.new(256) { |factor| Array.new(256) { |byte| BYTES[multiply(byte, factor)] }.join }

    attr_reader :data, :parity, :total

    def initialize(data = 4, parity = 2)
      @data, @parity, @total = data, parity, data + parity
      identity = Array.new(data) { |row| Array.new(data) { |column| row == column ? 1 : 0 } }
      # A Cauchy matrix: whichever rows are lost, the ones that are left can be solved.
      extra = Array.new(parity) { |row| Array.new(data) { |column| self.class.invert((data + row) ^ column) } }
      @rows = identity + extra
    end

    # Cuts into K equal pieces, the last one filled up with zeros, and adds M more.
    def encode(bytes)
      size = [ (bytes.bytesize + data - 1) / data, 1 ].max
      pieces = Array.new(data) { |index| (bytes.byteslice(index * size, size) || "").b.ljust(size, "\0") }
      pieces + @rows.last(parity).map { |row| combine(row, pieces) }
    end

    # pieces: { index => bytes }, any K of them. size: how long it was before.
    def decode(pieces, size)
      raise Unavailable, "#{pieces.size} of #{data} pieces" if pieces.size < data

      join(solve(pieces)).byteslice(0, size)
    end

    # One lost piece from K others.
    def rebuild(index, pieces) = combine(@rows[index], solve(pieces))

    private

    def join(pieces) = pieces.join

    def solve(pieces)
      return pieces.values_at(*0...data) if (0...data).all? { pieces.key?(it) }

      chosen = pieces.sort.first(data)
      inverse = invert(chosen.map { |index, _| @rows[index] })
      inverse.map { |row| combine(row, chosen.map(&:last)) }
    end

    # The sum of all pieces, each times its factor.
    def combine(factors, pieces)
      sum = 0
      factors.zip(pieces) do |factor, piece|
        next if factor.zero?

        sum ^= (factor == 1 ? piece : piece.tr(FROM, TABLES[factor])).unpack1("H*").to_i(16)
      end
      [ sum.to_s(16).rjust(pieces[0].bytesize * 2, "0") ].pack("H*")
    end

    # Gauss, as in school, with other numbers.
    def invert(matrix)
      size = matrix.size
      rows = matrix.each_with_index.map { |row, index| row + Array.new(size) { it == index ? 1 : 0 } }
      size.times do |column|
        pivot = (column...size).find { rows[it][column] != 0 }
        rows[column], rows[pivot] = rows[pivot], rows[column]
        factor = self.class.invert(rows[column][column])
        rows[column] = rows[column].map { self.class.multiply(it, factor) }
        size.times do |other|
          next if other == column || rows[other][column].zero?

          factor = rows[other][column]
          rows[other] = rows[other].zip(rows[column]).map { |a, b| a ^ self.class.multiply(b, factor) }
        end
      end
      rows.map { it.last(size) }
    end
  end
end
