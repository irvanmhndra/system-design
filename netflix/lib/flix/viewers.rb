module Flix
  # Pretend viewers over real HTTP: each picks a title to its taste, asks the control
  # plane where to get it, fetches the files with a Player deciding the quality, moves
  # to the next source when one fails, saves where it is, and says how it went.
  class Viewers
    SLICE = 0.1
    SAVE_EVERY = 8 # seconds of video
    STEER_EVERY = 3 # seconds

    attr_reader :results # one hash for each finished play

    # longest: files a viewer watches at most, for a demo that wants many short plays.
    def initialize(control, per_region: 4, seed: Random.new_seed, regions: REGIONS, longest: Catalog::SEGMENTS)
      @longest = longest
      @control = control
      @random = Random.new(seed)
      @results = []
      @threads = regions.flat_map do |region|
        Array.new(per_region) { |k| Thread.new(region, k, @random.rand(1 << 30)) { |where, i, own| watch_forever(where, "sim-#{where}-#{i}", Random.new(own)) } }
      end
    end

    def close
      @closed = true
      @threads.each(&:join)
    end

    private

    def watch_forever(region, profile, random)
      taste = Catalog.taste(Random.new(Zlib.crc32(profile)))
      link = World::LINKS.then { |links| left = random.rand; links.find { |share, _| (left -= share) <= 0 }&.last || links.last.last }
      until @closed
        sleep random.rand * 2
        watch(region, profile, random, taste, link) unless @closed
      end
    rescue StandardError => e
      warn "viewer #{profile}: #{e.class}: #{e.message}", e.backtrace.first(3)
      retry unless @closed
    end

    def watch(region, profile, random, taste, link)
      released = Http.get("#{@control}/api/ops", timeout: 1)&.dig("released")
      title = released && random.rand < 0.3 ? NEW : Catalog.pick(region, random, taste:)
      play = Http.get("#{@control}/api/play/#{title}?profile=#{profile}&region=#{region}&link=#{link}", timeout: 1) or return
      from = (play["resume"] / SEGMENT).floor
      stop = [ from + (random.rand < 0.6 ? @longest : 1 + random.rand(@longest)), Catalog::SEGMENTS ].min
      player = Player.new(title, from:, until_segment: stop)
      sources = play["sources"].map(&:first)
      at = 0
      steered = Flix.now
      saved = player.position
      kb = Hash.new(0)
      until player.done? || @closed
        if player.wants?
          if Flix.now - steered > STEER_EVERY # also when nothing is wrong: a better source may be there now
            sources = steer(play, sources[at]) || sources
            at = 0
            steered = Flix.now
          end
          name = sources[at]
          bitrate = player.bitrate
          started = Flix.now
          ok = Http.get("#{play['urls'][name]}/hls/#{title}/#{bitrate}/#{player.next_segment}.ts?link=#{link}", timeout: 2)
          pass(player, Flix.now - started)
          if ok
            player.fetched(bitrate, Flix.now - started)
            kb[name] += Catalog.kb(bitrate)
          else
            player.failed_over
            at += 1
            next if at < sources.size

            # Out of sources: ask again, steering may know better by now.
            sources = steer(play, nil) || sources
            at = 0
            pass(player, 0.5)
            sleep 0.5
          end
        else
          sleep SLICE
          pass(player, SLICE)
        end
        if player.position - saved >= SAVE_EVERY
          saved = player.position
          save(profile, title, player.position)
        end
      end
      save(profile, title, player.position)
      result = { "region" => region, "who" => "sim", "startup" => player.startup || 0, "stalls" => player.stalls, "stalled" => player.stalled_for,
                 "bitrate" => player.mean_bitrate, "failovers" => player.failovers, "watched" => player.watched - (from * SEGMENT) }
      Http.post("#{@control}/api/session", result, timeout: 1)
      @results << result.merge("title" => title, "profile" => profile, "position" => player.position, "kb" => kb, "done" => player.done?)
    end

    # As hls.js does it, not by asking to play again: that would count as another play.
    def steer(play, current) = Http.get("#{@control}#{play['steer']}&_HLS_pathway=#{current}", timeout: 1)&.fetch("PATHWAY-PRIORITY")

    # Time went by while fetching: the picture played on, or stalled.
    def pass(player, seconds)
      slices = (seconds / SLICE).ceil
      slices.times { player.tick(seconds / slices) }
    end

    def save(profile, title, position) = Http.post("#{@control}/api/progress", { "profile" => profile, "title" => title, "position" => position, "at" => Flix.clock, "device" => "sim" }, timeout: 1)
  end
end
