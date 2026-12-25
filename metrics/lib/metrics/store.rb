module Metrics
  # The newest hours in memory, protected by the log. Everything older in blocks.
  class Store
    HOUR = 3_600_000 # all times are in milliseconds

    attr_reader :blocks, :labels

    def initialize(directory, block: 2 * HOUR, keep: 15 * 24 * HOUR)
      @directory, @block, @keep = directory, block, keep
      @lock = Mutex.new
      FileUtils.mkdir_p(directory)
      FileUtils.rm_f(Dir[File.join(directory, "*.tmp")])
      load
    end

    # samples: [[labels, value]], all of one moment. Returns how many were taken. A series
    # only goes forward in time, so sending something again doesn't count it twice.
    def add(time, samples)
      @lock.synchronize do
        known = @labels.size
        taken = samples.filter_map do |labels, value|
          id = @labels.add(labels)
          [ id, time, value.to_f ] if time > @last.fetch(id, @saved_until - 1)
        end
        taken.uniq!(&:first)
        return 0 if taken.empty?

        fresh = (known...@labels.size).map { |id| [ id, @labels[id] ] }
        @wal.append("s" => fresh, "v" => taken.map { |id, at, value| [ id, at, encode(value) ] })
        taken.each { |id, at, value| remember(id, at, value) }
        taken.size
      end
    end

    # { labels => [[time, value], …] } for the series that match.
    def read(where, from, to)
      @lock.synchronize do
        @labels.find(where).each_with_object({}) do |id, found|
          labels = @labels[id]
          samples = @blocks.select { |block| block.to > from && block.from <= to }.flat_map { |block| block.samples(labels, from, to) }
          (@head[id] || []).each { |chunk| samples.concat(chunk.samples.select { |time, _| time.between?(from, to) }) if chunk.last >= from && chunk.first <= to }
          found[labels] = samples unless samples.empty?
        end
      end
    end

    # Moves whole block lengths out of memory once they are past, with half a length to
    # spare for scrapes that are late. Then throws away what is too old.
    def tidy(now)
      @lock.synchronize do
        while (from = oldest) && (start = from - from % @block) + @block * 1.5 <= now
          save(start, start + @block)
        end
        old, @blocks = @blocks.partition { |block| block.to < now - @keep }
        old.each(&:delete)
      end
    end

    def stats
      @lock.synchronize { { series: @labels.size, blocks: @blocks.size, block_bytes: @blocks.sum(&:bytesize), log_bytes: @wal.size, in_memory: @head.values.sum { |chunks| chunks.sum(&:count) } } }
    end

    def close = @wal.close

    private

    def load
      @labels = Labels.new
      @head = {} # id => chunks
      @last = {} # id => time of the newest sample
      @blocks = Dir[File.join(@directory, "*.block")].map { |path| Block.new(path) }.sort_by(&:from)
      @saved_until = @blocks.last&.to || 0
      @blocks.each { |block| block.labels.each { |labels| @labels.add(labels) } }
      @wal = Wal.new(File.join(@directory, "head.log"))
      ids = {} # the numbers in the log are from an earlier life
      @wal.each do |record|
        record["s"].each { |id, labels| ids[id] = @labels.add(labels) }
        # We may have died between writing a block and shortening the log.
        record["v"].each { |id, time, value| remember(ids.fetch(id), time, decode(value)) if time >= @saved_until }
      end
      start_log
    end

    def remember(id, time, value)
      chunks = @head[id] ||= []
      chunks << Chunk.new if chunks.empty? || chunks.last.full?
      chunks.last.add(time, value)
      @last[id] = time
    end

    def oldest = @head.each_value.filter_map { |chunks| chunks.first&.first }.min

    def save(from, to)
      parts = @head.to_h { |id, chunks| [ id, chunks.flat_map(&:samples).partition { |time, _| time < to } ] }
      series = parts.reject { |_, (old, _)| old.empty? }.to_h { |id, (old, _)| [ @labels[id], old ] }
      @blocks << Block.write(@directory, from, to, series)
      @saved_until = to
      @head = {}
      parts.each { |id, (_, rest)| rest.each { |time, value| remember(id, time, value) } }
      start_log
    end

    def start_log
      values = @head.flat_map { |id, chunks| chunks.flat_map(&:samples).map { |time, value| [ id, time, encode(value) ] } }
      @wal.replace("s" => Array.new(@labels.size) { |id| [ id, @labels[id] ] }, "v" => values)
    end

    # JSON has no NaN and no infinity.
    def encode(value) = value.finite? ? value : value.to_s
    def decode(value) = value.is_a?(String) ? { "NaN" => Float::NAN, "Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY }.fetch(value) : value.to_f
  end
end
