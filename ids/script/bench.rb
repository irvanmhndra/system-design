# How fast ids are made, and what they do to a primary key. The snowflakes for the
# table are made in SQL: four workers, 40 ids per millisecond.
require "bundler/setup"
require_relative "../lib/ids"

URL = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/ids_test")
raise "use a database that ends in _test" unless URL.end_with?("_test")

ROWS = Integer(ENV.fetch("ROWS", 6_000_000))
clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
time = ->(&work) { from = clock.(); work.call; clock.() - from }
db = PG.connect(URL)
db.exec("SET client_min_messages = warning")
Ids::Registry.new(URL).close

snowflake = Ids::Snowflake.new(1, window: [ 0, Ids::Layout::LAST_TIME ])
blocks = Ids::Blocks.new(db, "bench")
db.exec("CREATE SEQUENCE IF NOT EXISTS one_by_one")
puts "making an id"
{ "snowflake" => -> { snowflake.next_id }, "block of 1000" => -> { blocks.next_id }, "uuid7" => -> { Ids::Uuid7.generate },
  "ask Postgres each time" => -> { db.exec("SELECT nextval('one_by_one')") } }.each do |name, make|
  count = name.start_with?("ask") ? 20_000 : 200_000
  puts "  %-24s %7.2f us" % [ name, time.() { count.times { make.call } } / count * 1e6 ]
end

puts "#{ROWS} rows, one million at a time (seconds), then the size of the key"
kinds = {
  "bigint, counted" => [ "bigint", "$1::bigint + n" ],
  "snowflake" => [ "bigint", "(31536000000 + ($1::bigint + n) / 40 << 22) | (n % 4 << 12) | n % 40" ],
  "uuid v7" => [ "uuid", "uuidv7()" ],
  "uuid v4" => [ "uuid", "gen_random_uuid()" ]
}
kinds.each do |name, (type, id)|
  db.exec("DROP TABLE IF EXISTS bench; CREATE TABLE bench (id #{type} PRIMARY KEY, body text NOT NULL); CHECKPOINT")
  wal = db.exec("SELECT pg_current_wal_lsn()").getvalue(0, 0)
  took = (0...ROWS / 1_000_000).map do |part|
    expression = id.sub("$1::bigint", (part * 1_000_000).to_s)
    time.() { db.exec("INSERT INTO bench SELECT #{expression}, 'an order' FROM generate_series(1, 1000000) n") }
  end
  size, written = db.exec("SELECT pg_relation_size('bench_pkey') / 1e6, pg_wal_lsn_diff(pg_current_wal_lsn(), '#{wal}') / 1e6").values[0].map(&:to_f)
  puts "  %-16s %s   key %4.0f MB, log %5.0f MB" % [ name, took.map { "%5.1f" % _1 }.join(" "), size, written ]
end
db.exec("DROP TABLE bench; DROP SEQUENCE one_by_one")
