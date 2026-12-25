module Storage
  # One big file with thousands of shards, one after the other. A file for each shard
  # would need several reads from disk only to find it, and a disk full of small files
  # runs out of inodes before it runs out of space.
  #
  #   magic 2 | kind 1 | id 16 | size 4 | crc of the data 4 | crc of this header 4 | data
  #
  # Files only grow. Deleting writes a tombstone; the space comes back when the file is
  # compacted.
  class Volume
    HEADER = "a2Ca16NN"
    HEADER_SIZE = 31
    MAGIC = "OS"
    PUT, TOMBSTONE = 1, 2
    Record = Data.define(:kind, :id, :offset, :size, :crc) do
      def bytes = HEADER_SIZE + size
      def put? = kind == PUT
    end

    attr_reader :number, :path, :size

    def initialize(path)
      @path = path
      @number = File.basename(path, ".vol").to_i
      @file = File.open(path, File::RDWR | File::CREAT | File::BINARY)
      @size = @file.size
    end

    def append(kind, id, data = "")
      crc = Zlib.crc32(data)
      header = [ MAGIC, kind, id, data.bytesize, crc ].pack(HEADER)
      header << [ Zlib.crc32(header) ].pack("N")
      record = Record.new(kind:, id:, offset: @size, size: data.bytesize, crc:)
      @file.pwrite(header + data, @size)
      @size += record.bytes
      record
    end

    # Only what is on the disk may be confirmed.
    def sync = @file.fdatasync

    def read(record)
      data = record.size.zero? ? "".b : @file.pread(record.size, record.offset + HEADER_SIZE)
      raise Corrupt, "shard #{record.id.unpack1("H*")}" unless Zlib.crc32(data) == record.crc

      data
    rescue EOFError
      raise Corrupt, "shard #{record.id.unpack1("H*")} is cut off"
    end

    # All records, only by their headers. `last`: this is the file that was written to
    # when the machine went down, so its end may be half a record. That was never
    # confirmed to anybody and is cut off. In an older file a broken header means a
    # broken disk: what comes after it can't be found, and the keeper makes it again.
    def scan(last: false)
      records, offset = [], 0
      while offset < @size
        record = parse(offset)
        break unless record && offset + record.bytes <= @size
        break if last && offset + record.bytes == @size && !readable?(record)

        records << record
        offset += record.bytes
      end
      if last
        @file.truncate(offset)
        @size = offset
      elsif offset < @size
        warn "#{path} can't be read after #{offset}"
      end
      records
    end

    def delete
      @file.close
      File.delete(path)
    end

    def close = @file.close

    private

    def parse(offset)
      header = @file.pread(HEADER_SIZE, offset)
      return if header.bytesize < HEADER_SIZE || Zlib.crc32(header.byteslice(0, 27)) != header.unpack1("@27N")

      magic, kind, id, size, crc = header.unpack(HEADER)
      Record.new(kind:, id:, offset:, size:, crc:) if magic == MAGIC
    rescue EOFError
      nil
    end

    def readable?(record)
      read(record)
      true
    rescue Corrupt
      false
    end
  end
end
