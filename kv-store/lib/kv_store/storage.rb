module KvStore
  # Keeps keys and values on one disk: a log-structured merge tree. It knows
  # nothing about the other nodes.
  #
  #   write: append to the log, then change a Hash in memory (the memtable)
  #   flush: when the memtable is big, write it out as a sorted table
  #   read:  memtable first, then the tables from new to old
  #
  # The disk only ever sees appends, which are fast. The price is paid later:
  # old values stay around until #compact merges the tables.
  class Storage
    TABLES_TO_COMPACT = 4

    def initialize(dir, memtable_bytes: 1024 * 1024)
      FileUtils.mkdir_p(dir)
      @dir = dir
      @memtable_bytes = memtable_bytes
      @lock = Mutex.new
      @compacting = Mutex.new
      @guard = File.open(File.join(dir, "LOCK"), "w")
      raise "#{dir} is in use by another process" unless @guard.flock(File::LOCK_EX | File::LOCK_NB)

      recover
    end

    def get(key)
      key = key.b
      tables = @lock.synchronize do
        return @memtable[key] if @memtable.key?(key)

        @tables
      end
      tables.reverse_each { |table| (found = table.get(key)) and return found.first }
      nil
    end

    # Returns a ticket. The write is safe once #sync(ticket) returns. Two steps,
    # so that the caller can wait for the disk without holding its own lock.
    def put(key, value)
      @lock.synchronize do
        remember(key.b, value&.b)
        position = @wal.append(key, value)
        ticket = [ @wal, position ]
        flush if @size >= @memtable_bytes
        ticket
      end
    end

    # A removal is written down too, because older tables still have the key.
    def delete(key) = put(key, nil)

    # A ticket for everything written until now.
    def ticket = @lock.synchronize { [ @wal, @wal.position ] }

    def sync(ticket)
      wal, position = ticket
      wal.sync(position)
    end

    # Every key with from <= key < to, in order, as it was at this moment.
    def each(from = nil, to = nil, &)
      return enum_for(:each, from, to) unless block_given?

      memtable, tables = @lock.synchronize do
        [ @memtable.select { |key, _| (!from || key >= from) && (!to || key < to) }, @tables ]
      end
      sources = [ memtable.sort_by(&:first).each, *tables.reverse.map { |table| table.each(from, to) } ]
      merge(sources) { |key, value| yield key, value if value }
    end

    # Merges tables of similar size into one, and forgets overwritten values.
    # Returns the number of tables merged. Reads and writes go on meanwhile.
    def compact
      @compacting.synchronize do
        all = @lock.synchronize { @tables }
        chosen = similar_tables(all)
        return 0 if chosen.size < TABLES_TO_COMPACT

        # "Removed" may only be forgotten when no older table is left that still
        # has the key. Otherwise the old value would come back.
        oldest_included = chosen.first.equal?(all.first)
        path = @lock.synchronize { next_table_path }
        merged = SSTable.write(path, enum_for(:merge, chosen.reverse.map(&:each)).lazy
          .reject { |_, value| value.nil? && oldest_included })
        @lock.synchronize do
          at = @tables.index(chosen.first)
          @tables = @tables[0...at] + [ merged ] + @tables[(at + chosen.size)..]
          save_manifest
        end
        chosen.each { |table| File.delete(table.path) } # open readers keep their file until they're done
        chosen.size
      end
    end

    def flush_now = @lock.synchronize { flush }

    def stats
      @lock.synchronize { { "memtable_keys" => @memtable.size, "tables" => @tables.map(&:count), "table_bytes" => @tables.sum(&:bytes) } }
    end

    def close
      @compacting.synchronize { @lock.synchronize { @wal.close } }
      @guard.close
    end

    private

    # MANIFEST says which files count. It is replaced in one step (rename), so
    # after a crash either the old or the new list is there, never half of one.
    def recover
      manifest = File.exist?(manifest_path) ? JSON.parse(File.read(manifest_path)) : { "tables" => [], "log" => 0, "next" => 1 }
      @log_number = manifest["log"]
      @next_table = manifest["next"]
      @tables = manifest["tables"].map { |name| SSTable.new(File.join(@dir, name)) }
      Dir.children(@dir).each do |name| # leftovers of a flush or merge that didn't finish
        File.delete(File.join(@dir, name)) if name.match?(/\.table(\.tmp)?\z/) && !manifest["tables"].include?(name)
        File.delete(File.join(@dir, name)) if name.end_with?(".log") && name != File.basename(log_path)
      end
      clear_memtable
      Wal.replay(log_path) { |key, value| remember(key, value) } if File.exist?(log_path)
      @wal = Wal.new(log_path)
      save_manifest
    end

    def remember(key, value)
      @size += key.bytesize + (value&.bytesize || 0) + 50
      @memtable[key] = value
    end

    def clear_memtable
      @memtable = {}
      @size = 0
    end

    # Only when the table is on disk and in the manifest may the log go.
    def flush
      return if @memtable.empty?

      table = SSTable.write(next_table_path, @memtable.sort_by(&:first))
      old_log = @wal
      @tables += [ table ]
      @log_number += 1
      @wal = Wal.new(log_path)
      save_manifest
      clear_memtable
      old_log.close
      File.delete(old_log.path)
    end

    # From new to old, as long as the next table isn't much bigger than all
    # chosen ones together. So a big table is rewritten only rarely.
    def similar_tables(tables)
      chosen = []
      tables.reverse_each do |table|
        break if chosen.any? && table.bytes > 2 * chosen.sum(&:bytes)

        chosen.unshift(table)
      end
      chosen
    end

    # `sources` go from new to old, each in key order. The newest value wins.
    def merge(sources)
      advance = lambda do |source|
        source.next
      rescue StopIteration
        nil
      end
      sources = sources.map(&:to_enum)
      heads = sources.map(&advance)
      while (key = heads.filter_map { |head| head&.first }.min)
        newest = nil
        heads.each_with_index do |head, i|
          next unless head && head.first == key

          newest ||= head
          heads[i] = advance.call(sources[i])
        end
        yield newest
      end
    end

    def save_manifest
      temporary = "#{manifest_path}.tmp"
      File.open(temporary, "w") do |file|
        file.write(JSON.generate("tables" => @tables.map { |table| File.basename(table.path) }, "log" => @log_number, "next" => @next_table))
        file.fsync
      end
      File.rename(temporary, manifest_path)
      File.open(@dir, &:fsync) # the new name is part of the directory
    end

    def next_table_path
      number = @next_table
      @next_table += 1
      File.join(@dir, format("%06d.table", number))
    end

    def manifest_path = File.join(@dir, "MANIFEST")
    def log_path = File.join(@dir, format("%06d.log", @log_number))
  end
end
