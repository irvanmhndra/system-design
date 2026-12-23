module Flix
  # An edge as a web server: HLS for players, its state for the control plane, copies
  # of whole titles for other edges at night. Players' links are simulated: a request
  # says how fast its viewer's link is, and the file comes at that speed, or slower
  # when the edge's own link is shared by more than it can carry.
  class EdgeApp
    CHUNK = 16_384
    FILL_KBPS = 400_000 # how fast a whole title is copied at night: about 0.8 s each

    attr_reader :edge

    def initialize(name, region:, dir:, media:, kbps:, capacity_kb:)
      @name = name
      @dir = dir
      @media = media
      @origin = name == "origin"
      @edge = Edge.new(name, region:, capacity_kb: @origin ? Float::INFINITY : capacity_kb, kbps:)
      @lock = Mutex.new
      @links = Hash.new(0) # transfer => the viewer's kbps
      @served_kb = 0.0
      @copied_kb = 0.0
      @filled = Hash.new(0.0) # where the night's copies came from
      @frozen_until = 0.0
      @wanted = nil
      @wake = ConditionVariable.new
      FileUtils.mkdir_p(dir)
      held = @origin ? Catalog.all : (JSON.parse(File.read(manifest)) rescue [])
      held.each { |title| @edge.place(title) }
      @filler = Thread.new { fill_forever } unless @origin
    end

    def call(env)
      request = Rack::Request.new(env)
      pause_while_frozen unless request.path_info == "/freeze"
      route(request)
    rescue Refused => e
      Http.json(e.code == "missing" ? 404 : 400, { "error" => e.message }, cors)
    end

    def close
      @lock.synchronize do
        @closed = true
        @wake.broadcast
      end
      @filler&.join
    end

    private

    def route(request)
      case [ request.request_method, request.path_info ]
      in [ "GET", "/status" ] then Http.json(200, status)
      in [ "GET", %r{\A/hls/(t\d{3})/(\d+)/index\.m3u8\z} ] then playlist($1, $2.to_i, link(request))
      in [ "GET", %r{\A/hls/(t\d{3})/(\d+)/(\d+)\.ts\z} ] then segment($1, $2.to_i, $3.to_i, link(request))
      in [ "GET", %r{\A/copy/(t\d{3})\z} ] then copy($1)
      in [ "POST", "/fill" ] then Http.json(202, fill(Http.body(request)))
      in [ "POST", "/freeze" ] then Http.json(200, freeze(Http.body(request)))
      else Http.json(404, { "error" => "not found" }, cors)
      end
    end

    def cors = { "access-control-allow-origin" => "*" }
    def manifest = File.join(@dir, "titles.json")
    def link(request) = Integer(request.params["link"] || 100_000, exception: false)&.clamp(100, 1_000_000) || 100_000

    def held!(title, bitrate)
      raise Refused.new("missing", "#{@name} doesn't hold #{title}") unless @lock.synchronize { @edge.holds?(title) }
      raise Refused.new("missing", "no such quality") unless LADDER.include?(bitrate)
    end

    def playlist(title, bitrate, link)
      held!(title, bitrate)
      lines = [ "#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:#{SEGMENT}", "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD" ]
      Catalog::SEGMENTS.times { |n| lines.push("#EXTINF:#{SEGMENT}.0,", "#{n}.ts?link=#{link}") }
      lines << "#EXT-X-ENDLIST"
      [ 200, cors.merge("content-type" => "application/vnd.apple.mpegurl", "cache-control" => "no-store"), [ lines.join("\n") + "\n" ] ]
    end

    def segment(title, bitrate, n, link)
      held!(title, bitrate)
      raise Refused.new("missing", "no such file") unless n < Catalog::SEGMENTS

      path = File.join(@media, Catalog.clip(title).to_s, bitrate.to_s, "#{n}.ts")
      size = File.exist?(path) ? File.size(path) : Catalog.kb(bitrate) * 1000 # without bin/media: zeros of the right size
      headers = cors.merge("content-type" => "video/mp2t", "content-length" => size.to_s, "cache-control" => "max-age=31536000, immutable")
      [ 200, headers, Transfer.new(self, File.exist?(path) ? path : nil, size, link) ]
    end

    # A file sent at the viewer's speed, or at its share of the edge's link.
    class Transfer
      def initialize(app, path, size, link) = (@app, @path, @size, @link = app, path, size, link)

      def each
        token = Object.new
        @app.send(:started, token, @link)
        file = @path && File.open(@path, "rb")
        left = @size
        while left.positive?
          chunk = file ? file.read([ CHUNK, left ].min) : ("\0" * [ CHUNK, left ].min)
          break if chunk.nil? || chunk.empty?

          left -= chunk.bytesize
          @app.send(:sleep_while_frozen)
          sleep(chunk.bytesize * 8.0 / (1000 * @app.send(:rate, @link)))
          yield chunk
        end
      ensure
        file&.close
        @app.send(:finished, token, @size)
      end
    end

    def started(token, link) = @lock.synchronize { @links[token] = link }

    def finished(token, size)
      @lock.synchronize do
        @links.delete(token)
        @served_kb += size / 1000.0
      end
    end

    def rate(link)
      demand = @lock.synchronize { @links.values.sum }
      link * [ 1.0, @edge.kbps / [ demand, 1 ].max.to_f ].min
    end

    def status
      @lock.synchronize do
        demand = @links.values.sum
        { "name" => @name, "region" => @edge.region, "titles" => @edge.titles, "load" => (demand / @edge.kbps.to_f).round(3), "kbps" => demand,
          "capacity_kbps" => @edge.kbps, "active" => @links.size, "used_kb" => @edge.used_kb, "capacity_kb" => (@origin ? nil : @edge.capacity_kb),
          "served_kb" => @served_kb.round, "copied_kb" => @copied_kb.round, "filled_kb" => @filled.transform_values(&:round), "filling" => @filling,
          "missing" => @wanted ? (@wanted - @edge.titles).size : 0 }
      end
    end

    # Another edge copies a whole title from here.
    def copy(title)
      raise Refused.new("missing", "#{@name} doesn't hold #{title}") unless @lock.synchronize { @edge.holds?(title) }

      sleep(Catalog.title_kb * 8.0 / FILL_KBPS)
      @lock.synchronize { @copied_kb += Catalog.title_kb }
      Http.json(200, { "title" => title, "kb" => Catalog.title_kb })
    end

    # Tonight's titles. What isn't wanted any more goes first, to make room; what is
    # missing is copied from a peer that has it, or else from the origin.
    def fill(body)
      raise Refused.new("bad_request", "the origin holds everything") if @origin

      titles = Array(body["titles"]).map(&:to_s) & Catalog.all
      sources = body["sources"].is_a?(Hash) ? body["sources"].transform_values(&:to_s) : {}
      @lock.synchronize do
        @wanted = titles
        @sources = sources
        @wake.signal
      end
      { "wanted" => titles.size }
    end

    def fill_forever
      loop do
        title, sources = @lock.synchronize do
          @wake.wait(@lock, 1) until @closed || (@wanted && (@edge.titles - @wanted).any?) || (@wanted && (@wanted - @edge.titles).any?)
          return if @closed

          (@edge.titles - @wanted).each { |old| @edge.drop(old) }
          [ (@wanted - @edge.titles).first, @sources ]
        end
        persist
        next unless title

        @filling = title
        source, = sources.find { |_, url| Http.get("#{url}/copy/#{title}", timeout: 5) }
        @lock.synchronize do
          # Nobody has it tonight, or there is no room: not again until the next plan.
          next @wanted -= [ title ] unless source && @edge.place(title)

          @filled[source] += Catalog.title_kb
        end
        @filling = nil
        persist
      end
    end

    def persist
      titles = @lock.synchronize { @edge.titles }
      File.write("#{manifest}.tmp", JSON.generate(titles))
      File.rename("#{manifest}.tmp", manifest) # whole or not at all, even after kill -9
    end

    # As if the machine stopped answering: everything waits, then fails.
    def freeze(body)
      seconds = Float(body["seconds"] || 15, exception: false)&.clamp(1, 120) || 15
      @frozen_until = Flix.now + seconds
      { "frozen" => seconds }
    end

    def sleep_while_frozen = (left = @frozen_until - Flix.now).positive? && sleep(left)

    def pause_while_frozen
      return unless sleep_while_frozen

      raise Refused.new("missing", "#{@name} was away")
    end
  end
end
