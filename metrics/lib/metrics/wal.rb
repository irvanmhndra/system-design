module Metrics
  # What isn't in a block yet lives in memory, so it is written here first. Records:
  #
  #   size 4 | crc 4 | JSON  {"s": [[id, labels]], "v": [[id, time, value]]}
  #
  # One record for each scrape. Reading ends at half a record; after reading, the store
  # writes a new log anyway.
  class Wal
    def initialize(path)
      @path = path
      @file = File.open(path, File::RDWR | File::CREAT | File::BINARY)
    end

    def each
      @file.rewind
      while (header = @file.read(8)) && header.bytesize == 8
        size, crc = header.unpack("NN")
        body = @file.read(size)
        break unless body && body.bytesize == size && Zlib.crc32(body) == crc

        yield JSON.parse(body)
      end
    end

    def append(record)
      @file.write(encode(record))
      @file.flush
      @file.fdatasync
    end

    # A new log with only this in it, in the place of the old one. Either the old or the
    # new one is there, whenever the power goes away.
    def replace(record)
      Files.write(@path, encode(record))
      @file.close
      @file = File.open(@path, File::RDWR | File::BINARY)
      @file.seek(0, IO::SEEK_END)
    end

    def size = @file.size
    def close = @file.close

    private

    def encode(record) = JSON.generate(record).b.then { |body| [ body.bytesize, Zlib.crc32(body) ].pack("NN") + body }
  end

  module Files
    module_function

    # Write beside it, sync, rename.
    def write(path, bytes)
      File.open("#{path}.tmp", "wb") do |file|
        file.write(bytes)
        file.fsync
      end
      File.rename("#{path}.tmp", path)
      File.open(File.dirname(path)) { |directory| directory.fsync }
    end
  end
end
