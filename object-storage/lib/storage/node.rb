module Storage
  # One disk full of shards. Knows nothing about objects, buckets or other nodes. Where
  # each shard is stays in memory, and is read from the volumes at the start.
  #
  # Ids are never used twice. That makes a lot of things simple: a shard never changes,
  # and what was deleted once stays deleted.
  class Node
    attr_reader :name

    def initialize(name, directory, volume_size: 64 * 1024 * 1024)
      @name, @directory, @volume_size = name, directory, volume_size
      @lock = Mutex.new
      FileUtils.mkdir_p(directory)
      load
    end

    def put(id, data)
      @lock.synchronize do
        raise Invalid, "deleted before" if @dead.include?(id)

        store(id, data) unless @places.key?(id) # sent again
        @active.sync
      end
    end

    def get(id)
      @lock.synchronize do
        volume, record = @places[id]
        raise NotFound, "no shard #{id.unpack1("H*")}" unless volume

        @volumes[volume].read(record)
      end
    end

    # Also remembers ids it never had: the put may still be on its way.
    def delete(ids)
      @lock.synchronize do
        ids.each do |id|
          next if @dead.include?(id)

          bury(id)
          @places.delete(id)
        end
        @active.sync
      end
    end

    # Which of these are fine? Reads them all, that is the point: disks lose bits
    # without telling anybody.
    def check(ids)
      ids.select do |id|
        get(id)
        true
      rescue NotFound, Corrupt
        false
      end
    end

    def stats
      @lock.synchronize { { shards: @places.size, live: @places.values.sum { |_, record| record.bytes }, disk: @volumes.values.sum(&:size), volumes: @volumes.size } }
    end

    # Copies what is alive out of files that are more than half garbage, then deletes
    # them. Returns how many files are gone.
    def compact(garbage: 0.5)
      @lock.synchronize do
        live = Hash.new(0)
        @places.each_value { |number, record| live[number] += record.bytes }
        old = @volumes.values.reject { |volume| volume == @active || live[volume.number] > volume.size * (1 - garbage) }
        old.each { |volume| move(volume) }
        old.size
      end
    end

    def close = @lock.synchronize { @volumes.each_value(&:close) }

    private

    def load
      @places = {}                               # id => [volume number, record]
      @dead = Set.new                            # ids with a tombstone
      @copies = Hash.new { |hash, id| hash[id] = Set.new } # id => volumes with its data, dead or alive
      @volumes = Dir[File.join(@directory, "*.vol")].map { |path| Volume.new(path) }.sort_by(&:number).to_h { [ it.number, it ] }
      @volumes.each_value do |volume|
        volume.scan(last: volume.number == @volumes.keys.last).each { |record| note(volume, record) }
      end
      @dead.each { |id| @places.delete(id) }
      @active = @volumes.values.last || open_next
    end

    def note(volume, record)
      if record.put?
        @places[record.id] = [ volume.number, record ]
        @copies[record.id] << volume.number
      else
        @dead << record.id
      end
    end

    def open_next
      number = (@volumes.keys.last || 0) + 1
      @active = @volumes[number] = Volume.new(File.join(@directory, "%08d.vol" % number))
      # The name of a new file is part of the directory, and that has to be saved too.
      File.open(@directory) { |directory| directory.fsync }
      @active
    end

    def room
      return if @active.size < @volume_size

      @active.sync
      open_next
    end

    def store(id, data)
      room
      note(@active, @active.append(Volume::PUT, id, data))
    end

    def bury(id)
      room
      note(@active, @active.append(Volume::TOMBSTONE, id))
    end

    # A tombstone may only go when no file has the data any more. Otherwise the next
    # start finds data without a tombstone, and what was deleted is back.
    def move(volume)
      records = volume.scan
      records.each { |record| @copies[record.id].delete(volume.number) if record.put? }
      records.each do |record|
        if record.put?
          store(record.id, volume.read(record)) if @places[record.id]&.first == volume.number
        elsif @copies[record.id].any?
          bury(record.id)
        else
          @dead.delete(record.id)
          @copies.delete(record.id)
        end
      rescue Corrupt
        @places.delete(record.id) # the keeper makes it again from the others
      end
      @active.sync
      @volumes.delete(volume.number).delete
    end
  end
end
