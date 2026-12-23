module MiniKafka
  # One partition on one disk. Batches are only ever added at the end; the whole file
  # is what consumers get. It is cut into segments, so that old ones can be deleted
  # as files.
  #
  # It isn't flushed to the disk for each batch. The operating system has the data at
  # once, so a killed process loses nothing, and against a dead machine there are
  # the copies on others.
  class Log
    class Damaged < StandardError; end

    Segment = Struct.new(:base, :file, :size, :index, :time)
    INDEX_EVERY = 4096

    attr_reader :end_offset, :epochs, :producers

    def initialize(dir, segment_bytes: 8 << 20)
      @dir = dir
      @segment_bytes = segment_bytes
      FileUtils.mkdir_p(dir)
      open_all
    end

    def start_offset = @segments.first.base
    def size = @segments.sum(&:size)
    def last_epoch = @end_offset > start_offset ? @epochs.last&.first : nil

    # The batch must have its offset and epoch already.
    def append(bytes, info = Batch.info(bytes))
      raise ArgumentError, "expected offset #{@end_offset}, got #{info.base}" unless info.base == @end_offset

      segment = @segments.last
      if segment.size.positive? && segment.size + bytes.bytesize > @segment_bytes
        segment.file.fsync # never looked at again when starting
        segment = add_segment(@end_offset)
      end
      begin
        written = segment.file.pwrite(bytes, segment.size)
        raise Errno::ENOSPC if written < bytes.bytesize
      rescue SystemCallError
        segment.file.truncate(segment.size)
        raise
      end
      note(segment, info)
    end

    # Whole batches from the one with this offset on, all below the limit. At least one if
    # there is one, even when it is bigger than max.
    def read(offset, max, limit = @end_offset)
      raise Refused, "out_of_range" unless offset.between?(start_offset, @end_offset)
      return "".b if offset >= limit

      segment = @segments[@segments.bsearch_index { |one| one.base > offset }&.pred || -1]
      entry = segment.index.bsearch_index { |base, _| base > offset }
      from = segment.index[entry ? entry - 1 : -1][1]
      bytes = pread(segment, from, max + INDEX_EVERY + Batch::HEADER_SIZE)
      at = 0
      first = nil
      while (info = Batch.info(bytes, at)) && info.next_offset <= limit
        if first.nil? && info.next_offset > offset
          first = at
          bytes = bytes.byteslice(0, at) << pread(segment, from + at, info.length) if at + info.length > bytes.bytesize
        end
        break if at + info.length > bytes.bytesize || (first && first < at && at + info.length - first > max)

        at += info.length
      end
      first ? bytes.byteslice(first, at - first) : "".b
    end

    # The last epoch up to this one that is in the log, and the offset where it ends.
    def end_of_epoch(epoch)
      i = @epochs.rindex { |one, _| one <= epoch }
      i ? [ @epochs[i][0], @epochs[i + 1]&.last || @end_offset ] : [ nil, start_offset ]
    end

    def epoch_at(offset) = @epochs.reverse_each.find { |_, start| start <= offset }&.first

    # Forgets everything from this offset on. A batch is kept or forgotten as a whole.
    def truncate(offset)
      return if offset >= @end_offset
      return reset(offset) if offset <= start_offset

      drop(@segments.pop) while @segments.last.base >= offset
      segment = @segments.last
      at = 0
      walk(segment) do |info, position|
        break if info.next_offset > offset

        at = position + info.length
      end
      segment.file.truncate(at)
      close
      open_all
    end

    # Begins anew, empty, at this offset.
    def reset(offset)
      drop(@segments.pop) while @segments.any?
      @end_offset = offset
      @epochs = []
      @producers = {}
      add_segment(offset)
    end

    # Deletes the oldest segments: too much data, or too old. Never what isn't
    # committed yet, and never the one that is being written.
    def clean(bytes:, older_than:, committed:)
      while @segments.size > 1 && @segments[1].base <= committed && ((bytes && size - @segments.first.size >= bytes) || (older_than && @segments.first.time < older_than))
        drop(@segments.shift)
      end
    end

    def close = @segments.each { |segment| segment.file.close }

    private

    def path(base) = File.join(@dir, "%020d.log" % base)

    def add_segment(base)
      File.open(path(base), File::RDWR | File::CREAT | File::BINARY, 0o600).then { |file| @segments << Segment.new(base, file, 0, [], 0) }
      @segments.last
    end

    def drop(segment)
      segment.file.close
      File.delete(path(segment.base))
    end

    def pread(segment, from, count) = from >= segment.size ? "".b : segment.file.pread([ count, segment.size - from ].min, from)

    def walk(segment)
      at = 0
      while at < segment.size && (info = Batch.info(pread(segment, at, Batch::HEADER_SIZE)))
        yield info, at
        at += info.length
      end
    end

    def note(segment, info)
      segment.index << [ info.base, segment.size ] if segment.index.empty? || segment.size - segment.index.last[1] >= INDEX_EVERY
      segment.size += info.length
      segment.time = info.time
      @end_offset = info.next_offset
      @epochs << [ info.epoch, info.base ] if @epochs.empty? || @epochs.last[0] < info.epoch
      return if info.producer.zero?

      @producers.delete(info.producer) # to the end: the one that was quiet longest is forgotten first
      @producers[info.producer] = [ info.sequence, info.count, info.base ]
      @producers.shift if @producers.size > 10_000
    end

    # Everything besides the files can be found out from them.
    def open_all
      @segments = []
      @epochs = []
      @producers = {}
      bases = Dir.children(@dir).filter_map { |name| name[/\A(\d{20})\.log\z/, 1]&.to_i }.sort
      @end_offset = bases.first || 0
      return add_segment(0) if bases.empty?

      bases.each do |base|
        segment = add_segment(base)
        raise Damaged, "#{path(base)} doesn't follow the one before, which ends at #{@end_offset}" unless base == @end_offset

        last = base == bases.last
        length = segment.file.size
        while segment.size < length
          # The last segment was being written when the process died, so each of its
          # batches is checked.
          info = Batch.info(segment.file.pread(Batch::HEADER_SIZE, segment.size))
          good = info && info.base == @end_offset && info.length >= Batch::HEADER_SIZE && segment.size + info.length <= length &&
                 (!last || Batch.whole?(segment.file.pread(info.length, segment.size), info))
          break unless good

          note(segment, info)
        end
        next if segment.size == length
        raise Damaged, "#{path(base)} is broken at byte #{segment.size}. Delete the folder, and this broker copies it from the others" unless last

        segment.file.truncate(segment.size)
      end
    end
  end
end
