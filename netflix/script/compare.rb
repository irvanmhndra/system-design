# How to fill the caches, compared.   ruby script/compare.rb [SEED]
#
# The same evening (12 new viewers a second, about 550 at once) with each way, in a
# simulation: five minutes to warm up, then five that count.
require "bundler/setup"
require_relative "../lib/flix"

seed = Integer(ARGV[0] || 1)
WAYS = { "pull (LRU)" => { mode: "pull" }, "pull, no waiting" => { mode: "pull", coalesce: false },
         "night, copies" => { how: "copy" }, "night, split" => { how: "split" } }.freeze

def table(title, columns, seed, ways = WAYS, warm: 300, **options)
  puts title
  puts format("  %-18s", "") + columns.map { |label, _| label.rjust(14) }.join
  ways.each do |name, way|
    world = Flix::World.new(seed:, **way, **options)
    world.run(warm) if warm.positive?
    world.reset!
    result = world.run(300)
    puts format("  %-18s", name) + columns.map { |_, key| (key == "offload" ? "#{(result[key] * 100).round(1)}%" : result[key].to_s).rjust(14) }.join
  end
  puts
end

origin = { "from edges" => "offload", "origin mean" => "origin_mean_mbps", "origin peak" => "origin_peak_mbps", "busiest edge" => "edge_peak_load" }
people = { "stalls" => "stalls", "startup p90" => "startup_p90", "quality" => "bitrate", "sources lost" => "failovers" }
table("An evening, the origin as fast as needed (Mbps)", origin, seed, WAYS.except("pull, no waiting"), origin_kbps: 10_000_000)
table("The same with cold caches", origin, seed, WAYS.except("pull, no waiting"), warm: 0, origin_kbps: 10_000_000)
table("300 viewers per region start the new series within 5 s", { "origin then" => "origin_peak_after_premiere_mbps" }.merge(people.first(3).to_h), seed, origin_kbps: 10_000_000, premiere_at: 400, burst: 300)
table("An origin of 150 Mbps", people, seed, WAYS.except("pull, no waiting"), origin_kbps: 150_000)
table("Edge jakarta-1 dies", people, seed, WAYS.except("pull, no waiting"), chaos: [ [ 400, :kill, "jakarta-1" ] ])
