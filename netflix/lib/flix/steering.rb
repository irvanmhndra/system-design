module Flix
  # Tells a player where to get a title, and tells every edge what to hold tomorrow.
  #
  # It only knows what edges report. An edge that hasn't reported for SILENT seconds is
  # left out, and so is one that is too busy, as long as another has the file.
  class Steering
    BUSY = 0.85 # of an edge's link
    SILENT = 3.0
    HEAD = 0.02 # a title with this share of a region's plays goes on every edge there

    Report = Struct.new(:region, :titles, :load, :at, keyword_init: true)

    def initialize(regions, mode: "fill", clock: -> { Flix.now })
      @regions = regions # edge name => region
      @mode = mode
      @clock = clock
      @reports = {}
    end

    def report(name, titles:, load:) = @reports[name] = Report.new(region: @regions.fetch(name), titles: titles.to_set, load:, at: @clock.())
    def up?(name) = (report = @reports[name]) && @clock.() - report.at <= SILENT
    def up = @regions.keys.select { |name| up?(name) }
    def load(name) = @reports[name]&.load || 0.0

    # Where to go, best first; the origin, which has everything but costs the most, last.
    # A player that is already somewhere calm and near stays there.
    def sources(title, region, current: nil)
      live = up
      return pull_sources(title, region, live) if @mode == "pull"

      holders = live.select { |name| @reports[name].titles.include?(title) }
      calm, busy = holders.partition { |name| load(name) < BUSY }
      near = lambda do |name|
        next 2 unless @regions[name] == region

        name == current ? 0 : 1
      end
      calm.sort_by { |name| [ near.(name), load(name), name ] } + busy.sort_by { |name| [ load(name), name ] } + [ "origin" ]
    end

    # A classic CDN doesn't know what an edge holds, so it sends a title always to the
    # same edge of the region, by hash, where it is most likely cached already.
    def pull_sources(title, region, live)
      near, far = live.partition { |name| @regions[name] == region }
      Flix.rank(title, near) + Flix.rank(title, far) + [ "origin" ]
    end

    # Tomorrow's titles for every edge, from what each region is expected to watch.
    # "split": the most watched titles go on every edge of a region, so their load is
    # shared, and the others on one edge each, chosen by hash, so the region holds as
    # many different titles as possible. "copy": every edge takes the top titles that
    # fit, which is simple and holds fewer different titles.
    def self.plan(regions, expected, capacity_kb:, how: "split")
      per_edge = capacity_kb / Catalog.title_kb
      regions.group_by { |_, region| region }.flat_map do |region, members|
        names = members.map(&:first).sort
        ranked = expected.fetch(region).sort_by { |title, share| [ -share, title ] }
        next names.map { |name| [ name, ranked.first(per_edge).map(&:first) ] } if how == "copy"

        held = names.to_h { |name| [ name, [] ] }
        ranked.each do |title, share|
          room = names.select { |name| held[name].size < per_edge }
          break if room.empty?

          (share >= HEAD ? room : Flix.rank(title, room).first(1)).each { |name| held[name] << title }
        end
        held.to_a
      end.to_h
    end
  end
end
