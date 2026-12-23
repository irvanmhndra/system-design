module Transactions
  # Records, one line each with its checksum, only ever appended. Whoever replays them
  # in order gets the same state again.
  module Journal
    class Damaged < StandardError; end

    def self.line(record) = JSON.generate(record).then { |json| "#{'%08x' % Zlib.crc32(json)} #{json}\n".b }

    def self.parse(line)
      return unless line.end_with?("\n") && line.getbyte(8) == 32

      json = line.byteslice(9, line.bytesize - 10)
      return unless line.byteslice(0, 8) == "%08x" % Zlib.crc32(json)

      JSON.parse(json.force_encoding("UTF-8"))
    rescue JSON::ParserError
      nil
    end

    # Many threads write; the first that waits syncs for all written by then. So a
    # hundred prepares can share one fsync.
    class Disk
      FULL_FSYNC = 51 # on a Mac, fsync leaves the data in the drive's memory

      attr_reader :written

      def initialize(path, sync: true)
        @path = path
        @sync = sync
        @records = []
        good = 0
        if File.exist?(path)
          broken = false
          File.open(path, "rb") do |file|
            file.each_line do |line|
              record = Journal.parse(line)
              next broken = true if record.nil?
              # Half a line at the end was never synced, so nobody was told about it.
              raise Damaged, "#{path} is broken before byte #{file.pos}, and it isn't the end" if broken

              @records << record
              good += line.bytesize
            end
          end
        end
        File.truncate(path, good) if File.exist?(path)
        @file = File.open(path, File::WRONLY | File::CREAT | File::APPEND | File::BINARY, 0o600)
        @file.sync = true
        @written = @durable = @records.size
        @write_lock = Mutex.new
        @sync_lock = Mutex.new
      end

      # Handed over once, at the start.
      def records = @records.tap { @records = [] }

      def append(record)
        line = Journal.line(record)
        @write_lock.synchronize do
          @file.write(line)
          @written += 1
        end
      end

      def wait(seq = @written)
        @sync_lock.synchronize do
          return if @durable >= seq

          target = @written
          RUBY_PLATFORM.include?("darwin") ? @file.fcntl(FULL_FSYNC, 0) : @file.fsync if @sync
          @durable = target
        end
      end

      def close = @file.close
    end

    # For the simulation: crash! forgets what nobody waited for.
    class Memory
      attr_reader :written

      def initialize
        @lines = []
        @durable = 0
        @lock = Mutex.new
      end

      def records = @lines.map { |line| JSON.parse(line) }

      def append(record)
        @lock.synchronize do
          @lines << JSON.generate(record)
          @written = @lines.size
        end
      end

      def wait(seq = nil) = @lock.synchronize { @durable = [ @durable, seq || @lines.size ].max }

      def crash!
        @lock.synchronize do
          @lines = @lines.first(@durable)
          @written = @lines.size
        end
      end

      def close; end
    end
  end
end
