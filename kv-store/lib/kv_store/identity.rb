module KvStore
  # Gives out dots, and never the same one twice. If that ever happened, two
  # different values would look like the same write, and one would be lost.
  #
  # - After a crash: numbers are reserved on disk 10,000 at a time.
  # - After the disk was replaced: the name has a random part, so a node that lost
  #   its memory is somebody new.
  # - After giving keys away: see #rename.
  class Identity
    RESERVE = 10_000

    attr_reader :actor

    def initialize(path, node_id)
      @path = path
      if File.exist?(path)
        saved = JSON.parse(File.read(path))
        @base, @epoch, @last = saved.values_at("base", "epoch", "reserved")
      else
        @base, @epoch, @last = "#{node_id}-#{SecureRandom.hex(4)}", 1, 0
      end
      @actor = "#{@base}.#{@epoch}"
      reserve
    end

    # Not thread-safe: Node calls it while holding its lock.
    def next_dot
      @last += 1
      reserve if @last > @reserved
      [ @actor, @last ]
    end

    # A context says "all of n4's writes up to 9". That's only true if n4 had all
    # its earlier writes to this key when it made number 9. A node that hands a key
    # over and forgets it can't promise that any more, so it goes on as "n4.2".
    def rename
      @epoch += 1
      @actor = "#{@base}.#{@epoch}"
      save
    end

    private

    def reserve
      @reserved = @last + RESERVE
      save
    end

    def save
      File.open("#{@path}.tmp", "w") do |file|
        file.write(JSON.generate("base" => @base, "epoch" => @epoch, "reserved" => @reserved))
        file.fsync
      end
      File.rename("#{@path}.tmp", @path)
      File.open(File.dirname(@path), &:fsync)
    end
  end
end
