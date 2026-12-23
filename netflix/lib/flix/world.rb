module Flix
  # Many viewers in one process with a pretend clock: edges, the origin, steering and
  # players, with links that share their bandwidth. For comparing how to fill the
  # caches, and for checking what happens when edges die, in minutes of video per
  # second of computer.
  class World
    TIMEOUT = 2.0 # a player gives up on a source that sends nothing for this long
    LINKS = [ [ 0.2, 1_000 ], [ 0.4, 3_000 ], [ 0.4, 8_000 ] ].freeze # viewers' kbps

    Viewer = Struct.new(:id, :region, :link, :player, :sources, :at, :download, :wait_until, keyword_init: true)
    Download = Struct.new(:via, :edge, :bitrate, :segment, :left_kb, :started, :stuck, :leader, :done, keyword_init: true)

    attr_reader :steering, :edges, :now

    def initialize(seed: 1, mode: "fill", how: "split", edges_per_region: 2, capacity_kb: 16 * Catalog.title_kb, edge_kbps: 200_000,
                   origin_kbps: 300_000, arrivals: 4.0, premiere_at: nil, premiere_share: 0.4, burst: 0, chaos: [], coalesce: true)
      @random = Random.new(seed)
      @mode = mode
      @now = 0.0
      @arrivals = arrivals # new viewers a second, in each region
      @premiere_at = premiere_at
      @premiere_share = premiere_share
      @burst = burst # viewers in each region who start the new series within 5 s of its release
      @chaos = chaos.sort_by(&:first)
      @origin_kbps = origin_kbps
      @edges = REGIONS.flat_map { |region| Array.new(edges_per_region) { |i| Edge.new("#{region}-#{i + 1}", region:, capacity_kb:, kbps: edge_kbps, mode:, coalesce:) } }.to_h { |edge| [ edge.name, edge ] }
      @steering = Steering.new(@edges.transform_values(&:region), mode:, clock: -> { @now })
      @viewers = []
      @ids = 0
      @loads = Hash.new(0.0)
      @next_report = 0.0
      reset!
      fill_at_night(how) if mode == "fill"
    end

    # Forget what was measured, to measure after the caches are warm.
    def reset!
      @stats = { "plays" => 0, "finished" => 0, "startups" => [], "stalls" => 0, "stalled" => 0.0, "watched" => 0.0, "bitrates" => [], "failovers" => 0,
                 "misses" => 0, "kb" => Hash.new(0.0), "origin_seconds" => Hash.new(0.0), "night_kb" => @stats ? @stats["night_kb"] : 0.0, "from_origin_kb" => 0.0, "delivered_kb" => 0.0, "since" => @now }
      @peak_load = 0.0
    end

    # What the regions are expected to watch tomorrow: the catalog's popularity, and the
    # new series, announced long before.
    def expected
      REGIONS.to_h do |region|
        shares = Catalog.popularity(region).transform_values { |share| share * (1 - (@premiere_at ? @premiere_share : 0)) }
        shares[NEW] = @premiere_share if @premiere_at
        [ region, shares ]
      end
    end

    def fill_at_night(how)
      plan = Steering.plan(@edges.transform_values(&:region), expected, capacity_kb: @edges.values.first.capacity_kb, how:)
      plan.each do |name, titles|
        titles.each { |title| @edges[name].place(title) && @stats["night_kb"] += Catalog.title_kb }
      end
    end

    def run(seconds, dt: 0.25)
      (seconds / dt).round.times { step(dt) }
      summary
    end

    def step(dt)
      @now += dt
      @chaos.shift.then { |_, what, name| @edges[name].up = (what == :revive) } while @chaos.any? && @chaos.first[0] <= @now
      report if @now >= @next_report
      arrive(dt)
      @viewers.each { |viewer| fetch(viewer) if viewer.download.nil? && viewer.player.wants? && @now >= viewer.wait_until }
      move(dt)
      @viewers.each { |viewer| viewer.player.tick(dt) }
      @viewers.reject! { |viewer| finish(viewer) if viewer.player.done? }
    end

    def released?(title) = title != NEW || (@premiere_at && @now >= @premiere_at)

    private

    def report
      @next_report = @now + 1
      @edges.each_value { |edge| @steering.report(edge.name, titles: edge.titles, load: @loads[edge.name]) if edge.up }
    end

    def arrive(dt)
      REGIONS.each do |region|
        poisson(@arrivals * dt).times { arrive_one(region) }
        poisson(@burst * dt / 5).times { arrive_one(region, NEW) } if @premiere_at && @now >= @premiere_at && @now < @premiere_at + 5
      end
    end

    # How many arrive in a step when they come independently, @arrivals a second.
    def poisson(mean)
      limit = Math.exp(-mean)
      count = -1
      product = 1.0
      while product > limit
        count += 1
        product *= @random.rand
      end
      count
    end

    def arrive_one(region, title = nil)
      title ||= @premiere_at && @now >= @premiere_at && @random.rand < @premiere_share ? NEW : Catalog.pick(region, @random)
      stop = @random.rand < 0.6 ? Catalog::SEGMENTS : 1 + @random.rand(Catalog::SEGMENTS) # many stop early
      left = @random.rand
      link = LINKS.find { |share, _| (left -= share) <= 0 }&.last || LINKS.last.last
      @viewers << Viewer.new(id: @ids += 1, region:, link:, player: Player.new(title, until_segment: stop), sources: @steering.sources(title, region), at: 0, wait_until: 0.0)
      @stats["plays"] += 1
    end

    # Starts the next file from the first source that may have it.
    def fetch(viewer)
      player = viewer.player
      bitrate = player.bitrate
      while viewer.at < viewer.sources.size
        name = viewer.sources[viewer.at]
        download = Download.new(bitrate:, segment: player.next_segment, left_kb: Catalog.kb(bitrate), started: @now, stuck: 0.0)
        if name == "origin"
          download.via = [ "origin" ]
        else
          edge = @edges[name]
          download.edge = edge
          found = edge.up ? edge.lookup(player.title, bitrate, player.next_segment) : :hit # a dead edge just doesn't answer
          if found == :miss
            @stats["misses"] += 1
            viewer.at += 1
            next
          end
          download.via = [ name ]
          if found.is_a?(Array)
            leader = found[1]
            if leader then download.leader = leader
            else
              download.via << "origin"
              edge.fetching(player.title, bitrate, player.next_segment, download)
            end
          end
        end
        viewer.download = download
        return
      end
      # Every source failed: ask steering again, in a moment.
      viewer.sources = @steering.sources(player.title, viewer.region)
      viewer.at = 0
      viewer.wait_until = @now + 0.5
    end

    def move(dt)
      active = @viewers.select { |viewer| (download = viewer.download) && (download.leader.nil? || download.leader.done) }
      demand = Hash.new(0.0)
      active.each { |viewer| viewer.download.via.each { |node| demand[node] += viewer.link } }
      factor = demand.to_h { |node, kbps| [ node, [ 1.0, capacity(node) / kbps ].min ] }
      @edges.each_key { |name| @loads[name] = demand[name] / capacity(name) }
      @peak_load = [ @peak_load || 0, *@loads.values ].max
      origin_kb = 0.0
      active.each do |viewer|
        download = viewer.download
        if download.via.any? { |node| node != "origin" && !@edges[node].up }
          download.stuck += dt
          fail_over(viewer) if download.stuck >= TIMEOUT
          next
        end
        kb = [ viewer.link * download.via.map { |node| factor[node] }.min * dt / 8, download.left_kb ].min
        download.left_kb -= kb
        download.via.each { |node| @stats["kb"][node] += kb }
        @stats["delivered_kb"] += kb
        if download.via.include?("origin")
          origin_kb += kb
          @stats["from_origin_kb"] += kb
        end
        finish_download(viewer) if download.left_kb <= 1e-9
      end
      @stats["origin_seconds"][@now.floor] += origin_kb
    end

    def capacity(node) = node == "origin" ? @origin_kbps : @edges[node].kbps

    def finish_download(viewer)
      download = viewer.download
      download.done = true
      download.edge.fetched(viewer.player.title, download.bitrate, download.segment) if download.via.size == 2
      viewer.player.fetched(download.bitrate, @now - download.started)
      viewer.download = nil
    end

    def fail_over(viewer)
      viewer.download.done = true # whoever waited for it fetches again
      viewer.download = nil
      viewer.player.failed_over
      viewer.at += 1
    end

    def finish(viewer)
      player = viewer.player
      @stats["finished"] += 1
      @stats["startups"] << player.startup if player.startup
      @stats["stalls"] += player.stalls
      @stats["stalled"] += player.stalled_for
      @stats["watched"] += player.watched
      @stats["bitrates"] << player.mean_bitrate
      @stats["failovers"] += player.failovers
    end

    def summary
      startups = @stats["startups"].sort
      origin = @stats["origin_seconds"].values.map { |kb| kb * 8 / 1000 } # Mbps
      {
        "plays" => @stats["plays"], "finished" => @stats["finished"], "watching" => @viewers.size,
        "startup_median" => startups[startups.size / 2]&.round(2), "startup_p90" => startups[(startups.size * 0.9).floor]&.round(2),
        "rebuffer" => (@stats["stalled"] / [ @stats["watched"], 1 ].max).round(4), "stalls" => @stats["stalls"],
        "bitrate" => (@stats["bitrates"].sum / [ @stats["bitrates"].size, 1 ].max).round, "failovers" => @stats["failovers"], "misses" => @stats["misses"],
        "offload" => (1 - (@stats["from_origin_kb"] / [ @stats["delivered_kb"], 1 ].max)).round(4),
        "origin_peak_mbps" => (origin.max || 0).round(1),
        "origin_peak_after_premiere_mbps" => (@premiere_at ? (@premiere_at.floor..(@premiere_at + 30)).map { |second| @stats["origin_seconds"][second] * 8 / 1000 }.max.round(1) : nil), "origin_mean_mbps" => (origin.sum / [ @now - @stats["since"], 1 ].max).round(1),
        "night_gb" => (@stats["night_kb"] / 1e6).round(2), "edge_gb" => @edges.keys.sum { |name| @stats["kb"][name] / 1e6 }.round(2),
        "edge_peak_load" => @peak_load.round(2)
      }
    end
  end
end
