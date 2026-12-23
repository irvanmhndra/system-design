module KvStore
  # Write-ahead log. A write is appended here before anyone hears "saved", so
  # what was only in memory can be read back after a crash.
  class Wal
    attr_reader :path

    # Reads the log back. A crash can cut the last record in half: the checksum
    # shows it, and everything from there on is cut off. Nobody was told that
    # this write had succeeded.
    def self.replay(path)
      bytes = File.binread(path)
      at = 0
      while at + 4 <= bytes.bytesize
        checksum = bytes.byteslice(at, 4).unpack1("N")
        key, value, finish = Entry.load(bytes, at + 4)
        break unless finish && Zlib.crc32(bytes.byteslice(at + 4, finish - at - 4)) == checksum

        yield key, value
        at = finish
      end
      File.truncate(path, at) if at < bytes.bytesize
    end

    def initialize(path)
      @path = path
      @file = File.open(path, "ab")
      @file.sync = true # no buffer in Ruby; the operating system still has one
      @written = @synced = 0
      @mutex = Mutex.new
      @finished = ConditionVariable.new
    end

    # Returns the position to pass to #sync. Callers take turns (Storage has a lock).
    def append(key, value)
      entry = Entry.dump(key, value)
      @file.write([ Zlib.crc32(entry) ].pack("N") + entry)
      @mutex.synchronize { @written += 1 }
    end

    def position = @mutex.synchronize { @written }

    # Waits until everything up to `position` is on the disk itself.
    #
    # Group commit: fsync is slow, but one call covers every write before it.
    # The first thread does it, and those that come meanwhile share the next one.
    def sync(position)
      @mutex.synchronize do
        while @synced < position
          raise IOError, "an earlier fsync failed" if @failed

          if @syncing
            @finished.wait(@mutex)
          else
            lead_sync
          end
        end
      end
    end

    def close
      sync(position)
      @file.close
    end

    private

    def lead_sync
      @syncing = true
      target = @written
      done = false
      @mutex.unlock
      begin
        @file.fsync
        done = true
      ensure
        @mutex.lock
        @syncing = false
        # After a failed fsync nobody knows what is on disk, and trying again
        # can wrongly report success. So this log never confirms anything again.
        done ? @synced = target : @failed = true
        @finished.broadcast
      end
    end
  end
end
