module MiniKafka
  # What producers send, brokers keep and consumers get: the same bytes all the way.
  # A broker writes only two things into them, the offset and its epoch; both are
  # before the part with the checksum, so nothing has to be calculated again.
  #
  #   base offset 8 | length 4 | epoch 4 | crc 4 | flags 1 | producer 8 | sequence 4 | count 4 | time 8 | records
  module Batch
    HEADER = "q>NNNCQ>NNq>".freeze
    HEADER_SIZE = 45
    CHECKED_FROM = 20
    MAX_SIZE = 1 << 20
    MAX_COUNT = 100_000
    COMPRESSED = 1
    NIL = 0xFFFFFFFF

    Info = Struct.new(:base, :length, :epoch, :crc, :flags, :producer, :sequence, :count, :time) do
      def next_offset = base + count
    end

    class Corrupt < StandardError; end

    module_function

    # records: [[key or nil, value], ...]. The producer's id and the sequence of the
    # first record tell a broker whether it has this batch already.
    def build(records, producer: 0, sequence: 0, time: (Time.now.to_f * 1000).to_i, compress: false)
      body = "".b
      records.each do |key, value|
        body << [ key ? key.bytesize : NIL, value.bytesize ].pack("NN")
        body << key.b if key
        body << value.b
      end
      body = Zlib::Deflate.deflate(body, 1) if compress
      checked = [ compress ? COMPRESSED : 0, producer, sequence, records.size, time ].pack("CQ>NNq>") << body
      [ 0, CHECKED_FROM + checked.bytesize, 0, Zlib.crc32(checked) ].pack("q>NNN") << checked
    end

    def info(bytes, at = 0)
      return if bytes.bytesize - at < HEADER_SIZE

      Info.new(*bytes.unpack(HEADER, offset: at))
    end

    def whole?(bytes, info = info(bytes))
      info && info.length == bytes.bytesize && info.count.between?(1, MAX_COUNT) && Zlib.crc32(bytes.byteslice(CHECKED_FROM..)) == info.crc
    end

    def stamp(bytes, base, epoch)
      bytes.dup.tap { |copy| copy.bytesplice(0, 8, [ base ].pack("q>")) && copy.bytesplice(12, 4, [ epoch ].pack("N")) }
    end

    # Yields the bytes and the info of each batch.
    def each(bytes)
      at = 0
      while at < bytes.bytesize
        info = info(bytes, at)
        raise Corrupt, "half a batch" if info.nil? || info.length < HEADER_SIZE || at + info.length > bytes.bytesize

        yield bytes.byteslice(at, info.length), info
        at += info.length
      end
    end

    def records(bytes, info = info(bytes))
      raise Corrupt, "batch at #{info&.base} is damaged" unless whole?(bytes, info)

      body = bytes.byteslice(HEADER_SIZE..)
      body = Zlib::Inflate.inflate(body) if info.flags & COMPRESSED != 0
      at = 0
      Array.new(info.count) do
        key_size, value_size = body.unpack("NN", offset: at)
        raise Corrupt, "batch at #{info.base} has too few records" if value_size.nil?

        at += 8
        key = nil
        if key_size != NIL
          key = body.byteslice(at, key_size).force_encoding("UTF-8")
          at += key_size
        end
        value = body.byteslice(at, value_size).force_encoding("UTF-8")
        at += value_size
        [ key, value ]
      end
    end
  end
end
