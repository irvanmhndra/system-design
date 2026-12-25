module Metrics
  # Some hours of all series in one file that never changes. Deleting old data means
  # deleting a file.
  #
  #   chunks, one after the other | index as JSON, compressed | its size, 4 bytes
  class Block
    attr_reader :path, :from, :to

    # series: { labels => [[time, value], …] }
    def self.write(directory, from, to, series)
      bytes, index = +"".b, []
      series.each do |labels, samples|
        chunks = samples.each_slice(Chunk::FULL).map do |slice|
          chunk = Chunk.new
          slice.each { |time, value| chunk.add(time, value) }
          place = [ bytes.bytesize, chunk.bytesize, chunk.count, chunk.first, chunk.last ]
          bytes << chunk.to_s
          place
        end
        index << [ labels, chunks ]
      end
      packed = Zlib.deflate(JSON.generate(index))
      path = File.join(directory, "#{from}-#{to}.block")
      Files.write(path, bytes << packed << [ packed.bytesize ].pack("N"))
      new(path)
    end

    def initialize(path)
      @path = path
      @from, @to = File.basename(path, ".block").split("-").map(&:to_i)
      index = File.open(path, "rb") do |file|
        file.seek(-4, IO::SEEK_END)
        size = file.read(4).unpack1("N")
        file.seek(-4 - size, IO::SEEK_END)
        JSON.parse(Zlib.inflate(file.read(size)))
      end
      @chunks = index.to_h
    end

    def labels = @chunks.keys

    # Only the chunks that this time touches are read.
    def samples(labels, from, to)
      places = (@chunks[labels] || []).select { |_, _, _, first, last| last >= from && first <= to }
      places.flat_map { |offset, size, count, _, _| Chunk.load(File.binread(@path, size, offset), count) }
        .select { |time, _| time.between?(from, to) }
    end

    def bytesize = File.size(@path)
    def delete = File.delete(@path)
  end
end
