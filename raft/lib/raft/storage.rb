module Raft
  # What a node must not forget: its term, its vote, its log and the snapshot that
  # replaces the beginning of the log.
  module Storage
    class Damaged < StandardError; end
    class Busy < StandardError; end

    EMPTY = { "index" => 0, "term" => 0, "data" => nil }.freeze

    # The parts that Memory and Disk share.
    module Log
      attr_reader :term, :vote, :snapshot

      def snapshot_index = @snapshot["index"]
      def last_index = snapshot_index + @log.size

      def term_at(index)
        return @snapshot["term"] if index == snapshot_index
        raise ArgumentError, "#{index} is in the snapshot" if index < snapshot_index

        @log[index - snapshot_index - 1]&.first
      end

      def entries(from, count)
        raise ArgumentError, "#{from} is in the snapshot" if from <= snapshot_index

        @log[from - snapshot_index - 1, count] || []
      end

      def save_state(term, vote)
        @term = term
        @vote = vote
        @state_dirty = true
      end
    end

    # For the simulation: sync keeps a copy, and crash! goes back to it.
    class Memory
      include Log

      def initialize
        @term = 0
        @vote = nil
        @snapshot = EMPTY
        @log = []
        sync
      end

      def append(index, entries)
        raise ArgumentError, "expected #{last_index + 1}, got #{index}" unless index == last_index + 1

        @log.concat(entries)
        @dirty = true
      end

      def truncate(index)
        raise ArgumentError, "#{index} is in the snapshot" if index <= snapshot_index

        @log.slice!((index - snapshot_index - 1)..)
        @dirty = true
      end

      def compact(index, data)
        term = term_at(index)
        @log = @log.drop(index - snapshot_index)
        @snapshot = { "index" => index, "term" => term, "data" => Marshal.load(Marshal.dump(data)) }
        @dirty = true
      end

      def restore(snapshot)
        @snapshot = Marshal.load(Marshal.dump(snapshot))
        @log = []
        @dirty = true
      end

      def sync
        return unless @dirty || @state_dirty || @durable.nil?

        @durable = Marshal.dump([ @term, @vote, @snapshot, @log ])
        @dirty = @state_dirty = false
      end

      # Everything since the last sync is gone.
      def crash!
        @term, @vote, @snapshot, @log = Marshal.load(@durable)
        @dirty = @state_dirty = false
      end
    end

    # Three files. The log is only appended to and cut at the end; state and snapshot are
    # replaced whole, by writing a new file and renaming it. The log's first line names
    # the snapshot it continues.
    class Disk
      include Log

      FULL_FSYNC = 51

      def initialize(dir, sync: true)
        FileUtils.mkdir_p(dir)
        @dir = dir
        @sync = sync
        @lock = File.open(path("lock"), "w")
        raise Busy, "another process uses #{dir}" unless @lock.flock(File::LOCK_EX | File::LOCK_NB)

        @term, @vote = File.exist?(path("state")) ? JSON.parse(File.read(path("state"))).values_at("term", "vote") : [ 0, nil ]
        @snapshot = read_snapshot || EMPTY
        open_log
      rescue JSON::ParserError
        @lock.close
        raise Damaged, "#{dir}/state is broken"
      rescue Damaged
        @lock.close
        raise
      end

      def append(index, entries)
        raise ArgumentError, "expected #{last_index + 1}, got #{index}" unless index == last_index + 1

        text = "".b
        entries.each_with_index do |(term, command), i|
          @offsets << @size + text.bytesize
          text << line([ index + i, term, command ])
          @log << [ term, command ]
        end
        written = @file.pwrite(text, @size)
        raise Errno::ENOSPC, "#{@dir}/log" if written < text.bytesize

        @size += text.bytesize
        @dirty = true
      end

      def truncate(index)
        raise ArgumentError, "#{index} is in the snapshot" if index <= snapshot_index

        at = index - snapshot_index - 1
        return if at >= @log.size

        @size = @offsets[at]
        @file.truncate(@size)
        @log.slice!(at..)
        @offsets.slice!(at..)
        @dirty = true
      end

      def sync
        write_file("state", JSON.generate({ "term" => @term, "vote" => @vote })) if @state_dirty
        to_disk(@file) if @dirty
        @dirty = @state_dirty = false
      end

      # The snapshot first: if the process dies in between, the log has entries the
      # snapshot has too, and they are skipped when reading.
      def compact(index, data)
        keep = @log.drop(index - snapshot_index)
        snapshot = { "index" => index, "term" => term_at(index), "data" => data }
        write_snapshot(snapshot, from_leader: false)
        rewrite(keep)
      end

      # Dying in between leaves a log that continues another snapshot, maybe with
      # entries of a leader that lost. It is thrown away when read.
      def restore(snapshot)
        write_snapshot(snapshot, from_leader: true)
        rewrite([])
      end

      def close
        @file.close
        @lock.close
      end

      private

      def path(name) = File.join(@dir, name)
      def line(entry) = JSON.generate(entry).then { |json| "#{'%08x' % Zlib.crc32(json)} #{json}\n".b }

      def parse(line)
        return unless line.end_with?("\n") && line[8] == " " && line[0, 8] == "%08x" % Zlib.crc32(line[9..-2])

        JSON.parse(line[9..].force_encoding("UTF-8"))
      end

      # On a Mac, fsync leaves the data in the drive's own memory.
      def to_disk(file)
        return unless @sync

        RUBY_PLATFORM.include?("darwin") ? file.fcntl(FULL_FSYNC, 0) : file.fsync
      end

      def write_file(name, text)
        File.open(path("#{name}.new"), "wb", 0o600) do |file|
          file.write(text)
          file.flush
          to_disk(file)
        end
        File.rename(path("#{name}.new"), path(name))
        File.open(@dir) { |dir| to_disk(dir) } if @sync
      end

      def write_snapshot(snapshot, from_leader:)
        json = JSON.generate(snapshot.merge("from_leader" => from_leader))
        write_file("snapshot", "#{Digest::SHA256.hexdigest(json)}\n#{json}")
        @snapshot = snapshot
        @from_leader = from_leader
      end

      def read_snapshot
        return unless File.exist?(path("snapshot"))

        digest, json = File.read(path("snapshot")).split("\n", 2)
        raise Damaged, "#{@dir}/snapshot is broken" unless json && Digest::SHA256.hexdigest(json) == digest

        snapshot = JSON.parse(json)
        @from_leader = snapshot.delete("from_leader")
        snapshot
      end

      def head(index, term) = "base #{index} #{term}\n".b

      def open_log
        @log = []
        @offsets = []
        good = 0
        if File.exist?(path("log")) && File.size(path("log")).positive?
          broken = false
          File.open(path("log"), "rb") do |file|
            first = file.gets
            raise Damaged, "#{@dir}/log doesn't start with its base" unless first&.match?(/\Abase \d+ \d+\n\z/)

            good = first.bytesize
            # Not the snapshot from the leader that it should continue: from before it.
            next if @from_leader && first != head(snapshot_index, @snapshot["term"])

            file.each_line do |line|
              entry = parse(line)
              if entry.nil?
                broken = true
                next
              end
              # Half a line at the end: it was never synced, so nobody was told about it.
              raise Damaged, "#{@dir}/log is broken before byte #{file.pos}, and it isn't the end" if broken

              index, term, command = entry
              if index > snapshot_index
                raise Damaged, "#{@dir}/log jumps from #{last_index} to #{index}" unless index == last_index + 1

                @offsets << good
                @log << [ term, command ]
              end
              good += line.bytesize
            end
          end
        end
        @file = File.open(path("log"), File::RDWR | File::CREAT | File::BINARY, 0o600)
        @file.truncate(good)
        @file.pwrite(head(0, 0), 0) if good.zero?
        @size = [ good, head(0, 0).bytesize ].max
      end

      def rewrite(entries)
        text = head(snapshot_index, @snapshot["term"]) + entries.each_with_index.map { |(term, command), i| line([ snapshot_index + 1 + i, term, command ]) }.join
        write_file("log", text)
        @file.close
        open_log
      end
    end
  end
end
