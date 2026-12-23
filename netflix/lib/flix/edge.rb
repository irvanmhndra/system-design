module Flix
  # A cache inside an internet provider's network: a disk, and a link it can't exceed.
  #
  # mode "fill" holds whole titles, placed there at night, and serves only those: a
  # player is never sent to an edge without the file. mode "pull" is a classic CDN: a
  # miss is fetched from the origin while the player waits, and the least recently used
  # files make room.
  class Edge
    attr_reader :name, :region, :mode, :capacity_kb, :used_kb, :kbps
    attr_accessor :up

    def initialize(name, region:, capacity_kb:, kbps:, mode: "fill", coalesce: true)
      @name, @region, @capacity_kb, @kbps, @mode = name, region, capacity_kb, kbps, mode
      @coalesce = coalesce
      @titles = Set.new
      @files = {} # pull: key => kb, oldest use first
      @fetching = {} # pull: key => whoever fetches it from the origin
      @used_kb = 0
      @up = true
    end

    def titles = @titles.to_a.sort
    def holds?(title) = @titles.include?(title)
    def room?(title) = @used_kb + Catalog.title_kb <= @capacity_kb || holds?(title)

    def place(title)
      return true if holds?(title)
      return false unless room?(title)

      @titles << title
      @used_kb += Catalog.title_kb
      true
    end

    def drop(title)
      @used_kb -= Catalog.title_kb if @titles.delete?(title)
    end

    # :hit, :miss (fill: go elsewhere), or for pull [:fetch, nil] when this request
    # goes to the origin, [:fetch, leader] when another request already does.
    def lookup(title, bitrate, segment)
      return (holds?(title) ? :hit : :miss) if @mode == "fill"

      key = Catalog.key(title, bitrate, segment)
      if (kb = @files.delete(key))
        @files[key] = kb # used now: to the young end
        return :hit
      end
      [ :fetch, (@fetching[key] if @coalesce) ]
    end

    # Pull: one request per file goes to the origin; the others wait for it.
    def fetching(title, bitrate, segment, by) = @fetching[Catalog.key(title, bitrate, segment)] ||= by

    def fetched(title, bitrate, segment)
      key = Catalog.key(title, bitrate, segment)
      @fetching.delete(key)
      return if @files.key?(key)

      kb = Catalog.kb(bitrate)
      while @used_kb + kb > @capacity_kb && (oldest = @files.first)
        @files.delete(oldest[0])
        @used_kb -= oldest[1]
      end
      @files[key] = kb
      @used_kb += kb
    end

    def files = @files.size
  end
end
