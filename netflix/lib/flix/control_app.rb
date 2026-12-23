module Flix
  # The control plane and the site: what to watch (home rows, search, details), where
  # to get it (steering), where you stopped (bookmarks), and every night, what each
  # edge should hold tomorrow. It never sends video itself.
  class ControlApp
    PUBLIC = File.expand_path("../../public", __dir__)
    FILES = { "/" => [ "index.html", "text/html; charset=utf-8" ], "/app.js" => [ "app.js", "text/javascript" ], "/app.css" => [ "app.css", "text/css" ] }.freeze
    PROFILES = %w[ana budi kids].freeze
    ANNOUNCED = 0.3 # the share of plays the new series is expected to take
    RECENT = 300 # seconds of plays that make "trending"

    def initialize(dir:, edges:, origin:, media:, night: 30, sync: true)
      @edges = edges # name => { "region", "url" }
      @origin = origin
      @media = media
      @night = night
      @steering = Steering.new(edges.transform_values { |edge| edge["region"] })
      @dir_lock = Flix.lock(dir)
      @bookmarks = Bookmarks.new(Journal::Disk.new(File.join(dir, "bookmarks"), sync:))
      @release_file = File.join(dir, "released")
      @released = File.exist?(@release_file)
      @lock = Mutex.new
      @status = {}
      @plays = [] # [time, region, title]
      @sessions = []
      @nights = []
      @together = [ 0, {} ]
      @threads = [ Thread.new { watch_edges }, (Thread.new { nights } if night) ].compact # night nil: only when asked
    end

    def call(env)
      request = Rack::Request.new(env)
      if request.get? && (name, type = FILES[request.path_info])
        return [ 200, { "content-type" => type, "cache-control" => "no-cache" }, [ File.read(File.join(PUBLIC, name)) ] ]
      end

      route(request)
    rescue Refused => e
      Http.json({ "forbidden" => 403, "missing" => 404 }.fetch(e.code, 422), { "error" => e.message })
    end

    def close
      @closed = true
      @threads.each(&:join)
    end

    private

    def route(request)
      params = request.params
      # Read before anything is done, also where the body isn't needed: that it is JSON
      # is what keeps other websites from pressing our buttons.
      body = Http.body(request) if request.post?
      case [ request.request_method, request.path_info ]
      in [ "GET", %r{\A/posters/(\d)\.jpg\z} ] then poster(Integer($1))
      in [ "GET", "/api/home" ] then Http.json(200, home(profile(params), region(params)))
      in [ "GET", "/api/search" ] then Http.json(200, search(params["q"].to_s))
      in [ "GET", %r{\A/api/titles/(t\d{3})\z} ] then Http.json(200, details(title!($1), profile(params), region(params)))
      in [ "GET", %r{\A/api/play/(t\d{3})\z} ] then Http.json(200, play(title!($1), profile(params), region(params), link(params)))
      in [ "GET", %r{\A/api/master/(t\d{3})\.m3u8\z} ] then master(title!($1), region(params), link(params))
      in [ "GET", %r{\A/api/steer/(t\d{3})\.json\z} ] then Http.json(200, steer(title!($1), region(params), params["_HLS_pathway"]))
      in [ "GET", "/api/ops" ] then Http.json(200, ops(params["title"]))
      in [ "POST", "/api/progress" ] then Http.json(200, progress(body))
      in [ "POST", "/api/session" ] then Http.json(200, session(body))
      in [ "POST", "/api/release" ] then Http.json(200, release)
      in [ "POST", "/api/night" ] then Http.json(200, night)
      in [ "POST", %r{\A/api/edges/([a-z]+-\d)/freeze\z} ] then Http.json(200, freeze($1))
      else Http.json(404, { "error" => "not found" })
      end
    end

    def profile(params) = params["profile"].to_s[/\A[a-z0-9-]{1,40}\z/] || PROFILES.first
    def region(params) = REGIONS.include?(params["region"]) ? params["region"] : REGIONS.first
    def link(params) = Integer(params["link"] || 100_000, exception: false)&.clamp(100, 1_000_000) || 100_000
    def title!(title) = Catalog.all.include?(title) ? title : raise(Refused.new("missing", "no such title"))
    def card(title) = Catalog.info(title).merge("poster" => "/posters/#{Catalog.clip(title)}.jpg", "released" => title != NEW || @released)

    def poster(clip)
      path = File.join(@media, clip.to_s, "poster.jpg")
      return Http.json(404, { "error" => "run bin/media" }) unless File.exist?(path)

      [ 200, { "content-type" => "image/jpeg", "cache-control" => "max-age=86400" }, [ File.binread(path) ] ]
    end

    def home(profile, region)
      seen = @bookmarks.watched(profile)
      rows = []
      continuing = @bookmarks.continuing(profile).first(12).map { |mark| card(mark["title"]).merge("position" => mark["position"].round(1)) }
      rows << { "title" => "Continue watching", "items" => continuing } if continuing.any?
      rows << { "title" => @released ? "New: #{Catalog.name(NEW)}" : "Coming soon", "items" => [ card(NEW) ] }
      rows << { "title" => "Trending in #{region.capitalize}", "items" => trending(region).first(12).map { |title| card(title) } }
      if (last = seen.find { |title| title != NEW })
        because = Rows.because(last, together, seen.to_set)
        rows << { "title" => "Because you watched #{Catalog.name(last)}", "items" => because.map { |title| card(title) } } if because.any?
      end
      liked = seen.map { |title| Catalog.genre(title) }.tally.sort_by { |genre, n| [ -n, genre ] }.map(&:first)
      (liked + Catalog::GENRES).uniq.first(3).each do |genre|
        picks = Catalog.popularity(region).select { |title, _| Catalog.genre(title) == genre }.sort_by { |title, share| [ -share, title ] }
        rows << { "title" => "Popular #{genre}", "items" => picks.first(12).map { |title, _| card(title) } }
      end
      { "profile" => profile, "region" => region, "profiles" => PROFILES, "rows" => rows }
    end

    def trending(region)
      counts = @lock.synchronize { @plays.select { |at, where, _| where == region && at > Flix.now - RECENT }.map(&:last).tally }
      return Catalog.popularity(region).sort_by { |title, share| [ -share, title ] }.map(&:first) if counts.values.sum < 20

      counts.sort_by { |title, n| [ -n, title ] }.map(&:first)
    end

    # "Because you watched" from everybody's histories, worked out again at most every
    # ten seconds: it doesn't need to be up to the second.
    def together
      @lock.synchronize do
        @together = [ Flix.now, Rows.together(@bookmarks.histories) ] if Flix.now - @together[0] > 10
        @together[1]
      end
    end

    # Names and genres. Plain words, so % and the like mean nothing special.
    def search(query)
      words = query.downcase.split.first(5)
      return { "query" => query, "items" => [] } if words.empty?

      found = Catalog.all.select { |title| words.all? { |word| "#{Catalog.name(title)} #{Catalog.genre(title)}".downcase.include?(word) } }
      { "query" => query, "items" => found.first(40).map { |title| card(title) } }
    end

    def details(title, profile, region)
      similar = Rows.because(title, together, Set[title]).first(8)
      similar = Catalog.popularity(region).select { |other, _| other != title && Catalog.genre(other) == Catalog.genre(title) }.max_by(8) { |_, share| share }.map(&:first) if similar.size < 4
      card(title).merge("position" => @bookmarks.at(profile, title).round(1), "similar" => similar.map { |other| card(other) })
    end

    def play(title, profile, region, link)
      raise Refused.new("forbidden", "#{Catalog.name(title)} isn't out yet") if title == NEW && !@released

      @lock.synchronize { @plays << [ Flix.now, region, title ] }
      resume = @bookmarks.at(profile, title)
      resume = 0.0 if resume >= @bookmarks.length * Bookmarks::DONE
      { "title" => card(title), "resume" => resume, "master" => "/api/master/#{title}.m3u8?region=#{region}&link=#{link}",
        "steer" => "/api/steer/#{title}.json?region=#{region}", "sources" => sources(title, region).map { |name| [ name, url(name) ] },
        "urls" => (@edges.keys + [ "origin" ]).to_h { |name| [ name, url(name) ] } }
    end

    def sources(title, region) = @lock.synchronize { @steering.sources(title, region) }
    def url(name) = name == "origin" ? @origin : @edges.fetch(name)["url"]

    # HLS content steering: every quality once per source ("pathway"), and a steering
    # server the player asks again every few seconds which pathway to use.
    def master(title, region, link)
      raise Refused.new("forbidden", "not out yet") if title == NEW && !@released

      # Steering can only choose from what is listed here, so the region's other edges
      # are listed too: one of them may get the title tonight, or be back in a moment.
      best = sources(title, region)
      pathways = best | @edges.select { |_, edge| edge["region"] == region }.keys
      lines = [ "#EXTM3U", "#EXT-X-VERSION:6",
                "#EXT-X-CONTENT-STEERING:SERVER-URI=\"/api/steer/#{title}.json?region=#{region}\",PATHWAY-ID=\"#{pathways.first}\"" ]
      pathways.each do |name|
        LADDER.zip(HEIGHTS).each do |bitrate, height|
          lines << "#EXT-X-STREAM-INF:BANDWIDTH=#{bitrate * 1150},RESOLUTION=#{height * 16 / 9 / 2 * 2}x#{height},PATHWAY-ID=\"#{name}\""
          lines << "#{url(name)}/hls/#{title}/#{bitrate}/index.m3u8?link=#{link}"
        end
      end
      [ 200, { "content-type" => "application/vnd.apple.mpegurl", "cache-control" => "no-store" }, [ lines.join("\n") + "\n" ] ]
    end

    # hls.js says where it is now. Two edges with nearly the same load take turns being
    # the calmest, and following that would move every player every few seconds.
    def steer(title, region, current)
      list = @lock.synchronize { @steering.sources(title, region, current:) }
      { "VERSION" => 1, "TTL" => 3, "PATHWAY-PRIORITY" => list }
    end

    def progress(body)
      title = title!(body["title"].to_s)
      # The newest wins by the devices' clocks, so one that runs ahead would win until
      # the others catch up: nothing is newer than now.
      at = [ Float(body["at"]), Flix.clock ].min
      saved = @bookmarks.save(profile(body), title, Float(body["position"]), at:, device: body["device"].to_s[0, 40])
      { "saved" => saved }
    rescue TypeError, ArgumentError
      raise Refused.new("bad_request", "position and at are numbers")
    end

    def session(body)
      fields = %w[startup stalls stalled bitrate failovers watched].to_h { |key| [ key, Float(body[key] || 0, exception: false) || 0.0 ] }
      @lock.synchronize do
        @sessions << fields.merge("at" => Flix.now, "region" => region(body), "who" => body["who"].to_s[0, 10])
        @sessions.shift while @sessions.size > 500
      end
      { "ok" => true }
    end

    def release
      File.write(@release_file, "")
      @released = true
      { "released" => true }
    end

    def freeze(name)
      raise Refused.new("missing", "no such edge") unless @edges.key?(name)

      Thread.new { Http.post("#{url(name)}/freeze", { "seconds" => 20 }, timeout: 0.5) }
      { "frozen" => name, "seconds" => 20 }
    end

    # Steering knows only what the edges say, so it asks them twice a second.
    def watch_edges
      until @closed
        answers = (@edges.keys + [ "origin" ]).map { |name| [ name, Thread.new { Http.get("#{url(name)}/status", timeout: 0.4) } ] }
        answers.each do |name, thread|
          next unless (status = thread.value).is_a?(Hash)

          @lock.synchronize do
            @status[name] = status.merge("seen" => Flix.now)
            @steering.report(name, titles: status["titles"], load: status["load"]) unless name == "origin"
          end
        end
        sleep 0.5
      end
    end

    def nights
      sleep 2 # the first right away, so the edges aren't empty for long
      until @closed
        night
        (@night * 10).round.times { break if @closed || !sleep(0.1) }
      end
    end

    # What each region will watch tomorrow: half what the catalog expects and half what
    # was played lately; and the new series, announced, whether it is out yet or not.
    def night
      expected = REGIONS.to_h do |region|
        played = @lock.synchronize { @plays.select { |at, where, _| where == region && at > Flix.now - (3 * @night) }.map(&:last).tally }
        total = [ played.values.sum, 1 ].max
        shares = Catalog.popularity(region).to_h { |title, share| [ title, (1 - ANNOUNCED) * ((0.5 * share) + (0.5 * played.fetch(title, 0) / total.to_f)) ] }
        [ region, shares.merge(NEW => ANNOUNCED) ]
      end
      capacity = @lock.synchronize { @status.values.filter_map { |status| status["capacity_kb"] }.min } || (16 * Catalog.title_kb)
      plan = Steering.plan(@edges.transform_values { |edge| edge["region"] }, expected, capacity_kb: capacity)
      plan.each do |name, titles|
        peers = @edges.select { |other, edge| other != name && edge["region"] == @edges[name]["region"] }.keys.sort
        sources = peers.to_h { |peer| [ peer, url(peer) ] }.merge("origin" => @origin)
        Thread.new { Http.post("#{url(name)}/fill", { "titles" => titles, "sources" => sources }, timeout: 1) }
      end
      @lock.synchronize do
        @nights << { "at" => Flix.clock, "titles" => plan.transform_values(&:size) }
        @nights.shift while @nights.size > 10
        @plays.reject! { |at, _, _| at < Flix.now - (6 * @night) - RECENT }
      end
      { "planned" => plan.transform_values(&:size) }
    end

    def ops(title)
      title = Catalog.all.include?(title) ? title : NEW
      @lock.synchronize do
        recent = @sessions.select { |session| session["at"] > Flix.now - 120 }
        startups = recent.map { |session| session["startup"] }.sort
        watched = recent.sum { |session| session["watched"] }
        {
          "released" => @released,
          "edges" => (@edges.keys + [ "origin" ]).map do |name|
            status = @status[name]
            up = name == "origin" ? (status && Flix.now - status["seen"] < 3) : @steering.up?(name)
            (status || { "name" => name, "titles" => [] }).merge("name" => name, "region" => name == "origin" ? "everywhere" : @edges[name]["region"], "up" => !!up)
          end,
          "steering" => { "title" => card(title), "regions" => REGIONS.to_h { |region| [ region, @steering.sources(title, region) ] } },
          "sessions" => { "count" => recent.size, "startup_median" => startups[startups.size / 2]&.round(2), "startup_p90" => startups[(startups.size * 0.9).floor]&.round(2),
                          "rebuffer" => watched.positive? ? (recent.sum { |session| session["stalled"] } / watched).round(4) : 0,
                          "bitrate" => recent.empty? ? 0 : (recent.sum { |session| session["bitrate"] } / recent.size).round,
                          "failovers" => recent.sum { |session| session["failovers"] }.round },
          "nights" => @nights.reverse,
          "trending" => REGIONS.to_h { |region| [ region, @plays.select { |at, where, _| where == region && at > Flix.now - RECENT }.map(&:last).tally.max_by(5) { |_, n| n }.map { |t, n| [ Catalog.name(t), n ] } ] }
        }
      end
    end
  end

  # One process per directory.
  def self.lock(dir)
    FileUtils.mkdir_p(dir)
    file = File.open(File.join(dir, "lock"), "w")
    return file if file.flock(File::LOCK_EX | File::LOCK_NB)

    file.close
    raise Refused.new("busy", "another process uses #{dir}")
  end
end
