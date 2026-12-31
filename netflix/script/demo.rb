# An evening with everything going wrong.   ruby script/demo.rb [FIRST_PORT]   ports 8311-8318
#
# Real processes: the edges are filled, viewers watch, the new series is released, and
# meanwhile edges are killed and frozen and the control plane dies. Then: did anybody
# notice?
require_relative "processes"

cluster = Processes.new(Integer(ARGV[0] || 8311), env: { "FLIX_NIGHT" => "15" })
failed = false
check = lambda do |ok, text|
  failed = true unless ok
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
end
median = ->(numbers, part = 0.5) { numbers.sort[(numbers.size * part).floor] || 0 }

begin
  cluster.start_all
  puts "the first night: 16 titles for each of 6 empty edges"
  edges = -> { Flix::Http.get("#{cluster.url('control')}/api/ops")&.fetch("edges")&.reject { |edge| edge["name"] == "origin" } || [] }
  started = Flix.now
  sleep 0.3 until edges.().then { |all| all.size == 6 && all.all? { |edge| edge["titles"].size == 16 } } || Flix.now - started > 60
  puts format("  filled in %.0f s", Flix.now - started)

  # An edge that is sending nothing can die without anybody having to move, so strike while
  # it is busy.
  busy = lambda do |name|
    limit = Flix.now + 6
    sleep 0.02 until Flix::Http.get("#{cluster.url(name)}/status", timeout: 0.5)&.fetch("active")&.positive? || Flix.now > limit
  end
  viewers = Flix::Viewers.new(cluster.url("control"), per_region: 12, seed: 4, longest: 10)
  started = Flix.now
  mark = nil
  held = nil
  plan = [
    [ 8, "release the new series", -> { Flix::Http.post("#{cluster.url('control')}/api/release", {}) } ],
    [ 14, "kill -9 edge jakarta-1", -> { held = edges.().find { |edge| edge["name"] == "jakarta-1" }["titles"]; busy.("jakarta-1"); cluster.signal("jakarta-1", "KILL") } ],
    [ 22, "freeze edge medan-1 for 8 s", -> { busy.("medan-1"); cluster.signal("medan-1", "STOP") } ],
    [ 30, "thaw medan-1", -> { cluster.signal("medan-1", "CONT") } ],
    [ 36, "kill -9 the control plane", lambda {
      mark = { "profile" => "ana", "title" => "t007", "position" => 33.0, "at" => Flix.clock, "device" => "tv" }
      Flix::Http.post("#{cluster.url('control')}/api/progress", mark)
      cluster.signal("control", "KILL")
    } ]
  ]
  back = nil
  plan.each do |at, text, action|
    sleep [ started + at - Flix.now, 0 ].max
    puts format("%5.1f s  %s", at, text)
    action.()
    next unless text.include?("jakarta-1")

    # What it holds the moment it is back, before any night could fill it again.
    back = Thread.new { sleep(0.1) until (status = Flix::Http.get("#{cluster.url('jakarta-1')}/status")); status }
  end
  sleep [ started + 60 - Flix.now, 0 ].max
  viewers.close

  results = viewers.results
  done = results.select { |result| result["done"] }
  kb = results.map { |result| result["kb"] }.reduce { |a, b| a.merge(b) { |_, x, y| x + y } }
  new_series = results.select { |result| result["title"] == Flix::NEW }
  new_kb = new_series.sum { |result| result["kb"].values.sum }
  watched = results.sum { |result| result["watched"] }
  stalled = results.sum { |result| result["stalled"] }
  puts
  puts "#{results.size} plays (#{new_series.size} of the new series), #{(watched / 60).round} minutes of video, #{(kb.values.sum / 1e3).round} MB"
  puts format("     startup %.2f s median, %.2f s for 9 in 10; mean quality %d kbps", median.(results.map { |result| result["startup"] }), median.(results.map { |result| result["startup"] }, 0.9), results.sum { |result| result["bitrate"] } / results.size)
  puts format("     %.1f%% of the bytes came from edges; %d times a player gave up on a source", 100 * (1 - (kb.fetch("origin", 0) / kb.values.sum.to_f)), results.sum { |result| result["failovers"] })
  puts format("     stalled: %d plays, %.2f%% of the time", results.count { |result| result["stalls"].positive? }, 100 * stalled / watched)

  check.(done.size > 40 && results.size - done.size <= 36, "#{done.size} plays went to where the viewer wanted to stop; the others were still on when the demo ended")
  check.(stalled / watched < 0.02, "hardly anybody noticed: under 2% of the time stalled")
  check.(results.sum { |result| result["failovers"] }.positive?, "players moved on from the edges that went away")
  check.(new_kb.positive? && new_series.sum { |result| result["kb"].fetch("origin", 0) }.zero?, "the new series didn't cost the origin a byte: #{(new_kb / 1e3).round} MB, all from edges")
  check.(back.value["titles"] == held.sort, "the killed edge came back with all it held, without copying anything")
  sleep 0.2 until (play = Flix::Http.get("#{cluster.url('control')}/api/play/t007?profile=ana")) || Flix.now - started > 120
  check.(play && play["resume"] == 33.0, "the control plane still knows where ana stopped, and that the series is out: #{Flix::Http.get("#{cluster.url('control')}/api/ops")&.fetch('released')}")
ensure
  viewers&.close
  cluster.close
end
exit 1 if failed
