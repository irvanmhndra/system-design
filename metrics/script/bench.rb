# How small samples get, and what too many labels cost.
require "bundler/setup"
require "tmpdir"
require_relative "../lib/metrics"

clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
time = ->(&work) { from = clock.(); work.call; clock.() - from }
random = Random.new(1)
walk = 50.0
count = 0
kinds = {
  "never changes (a limit, up)" => -> { 1.0 },
  "a counter, busy" => -> { count += random.rand(50..150) },
  "a gauge, whole numbers" => -> { (walk += random.rand(-2.0..2.0)).round },
  "a gauge, 2 decimals" => -> { (walk += random.rand(-2.0..2.0)).round(2) },
  "random floats" => -> { random.rand }
}
puts "bytes for a sample (16 without compression), every 15 s"
kinds.each do |name, value|
  [ [ "exactly", 0 ], [ "give or take 5 ms", 5 ] ].each do |label, jitter|
    at = 1_798_000_000_000
    size = Array.new(100) { chunk = Metrics::Chunk.new; 120.times { chunk.add((at += 15_000) + random.rand(-jitter..jitter), value.call) }; chunk.bytesize }.sum
    puts "  %-30s %-18s %5.2f" % [ name, label, size / 12_000.0 ]
  end
end

Dir.mktmpdir do |dir|
  store = Metrics::Store.new(dir)
  names = Array.new(1000) { |n| { Metrics::Labels::NAME => "hits", "path" => "/p#{n % 50}", "server" => "s#{n / 50}" } }
  took = time.() { 240.times { |n| store.add(n * 15_000, names.map { [ it, n * 7 ] }) } }
  puts "1000 series, an hour of samples: #{(240_000 / took).round} samples a second, log #{store.stats[:log_bytes] / 1_000_000} MB"
  puts "  rate over all, 1 hour in 60 steps: %.2f s" % time.() { Metrics::Query.new(metric: "hits", fn: "rate", agg: "sum").range(store, 0, 3_600_000, 60) }
  puts "  one server of 20:                  %.2f s" % time.() { Metrics::Query.new(metric: "hits", where: { "server" => "s3" }, fn: "rate", agg: "sum").range(store, 0, 3_600_000, 60) }
end

memory = -> { GC.start; `ps -o rss= -p #{Process.pid}`.to_i / 1024 }
puts "one metric, five requests of each user"
[ [ "without a user label", ->(_) { {} } ], [ "with user_id", ->(user) { { "user_id" => user.to_s } } ] ].each do |name, extra|
  Dir.mktmpdir do |dir|
    store, before = Metrics::Store.new(dir), memory.()
    5.times { |n| store.add(n * 15_000, Array.new(100_000) { |user| [ { Metrics::Labels::NAME => "hits", "path" => "/" }.merge(extra.(user)), n ] }) }
    puts "  %-22s %7d series, %4d MB more memory" % [ name, store.stats[:series], memory.() - before ]
  end
end
