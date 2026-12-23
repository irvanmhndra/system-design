# How fast, and what makes it so.   ruby script/bench.rb
require "bundler/setup"
require "tmpdir"
require_relative "../lib/exchange"

RANDOM = Random.new(5)
def now = Exchange.now
def number(value) = value.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
def order(account) = { "do" => "place", "account" => account, "symbol" => "KOPI", "side" => %w[buy sell].sample(random: RANDOM), "kind" => "limit", "price" => 1000 + RANDOM.rand(-20..20), "quantity" => RANDOM.rand(1..9) }
def people(count) = Array.new(count) { |i| { "do" => "open", "name" => "p#{i}", "digest" => "d#{i}" } }

# Orders and, for every third, a cancel of an earlier one.
def day(count)
  commands = people(50)
  ids = []
  count.times do
    if RANDOM.rand < 0.33 && ids.any?
      account, id = ids.delete_at(RANDOM.rand(ids.size))
      commands << { "do" => "cancel", "account" => account, "order" => id }
    else
      commands << order(RANDOM.rand(1..50))
      ids << [ commands.last["account"], commands.size ]
      ids.shift if ids.size > 5000
    end
  end
  commands.each_with_index { |command, i| command.merge!("sequence" => i + 1, "at" => i) }
end

COUNT = 100_000
commands = day(COUNT)
engine = Exchange::Engine.new
started = now
commands.each { |command| engine.apply(command) }
puts "The engine alone: #{number(commands.size / (now - started))} commands a second, one thread"

puts "\nOne cancel in a book with 20,000 waiting orders"
book = Exchange::Book.new
waiting = Array.new(20_000) { |i| Exchange::Engine::Order.new(i, 1, "KOPI", "buy", "limit", 1000 + RANDOM.rand(200), 5, 5, "open") }
waiting.each { |one| book.buy.add(one) }
list = waiting.sort_by { |one| [ -one.price, one.id ] }
some = waiting.sample(1000, random: RANDOM)
started = now
some.each { |one| book.buy.remove(one) }
fast = (now - started) / some.size
started = now
some.each { |one| list.delete_at(list.index { |other| other.id == one.id }) }
puts "  this book: %.1f µs    one sorted list: %.1f µs" % [ fast * 1e6, (now - started) / some.size * 1e6 ]

puts "\nWith the journal, every answer after an fsync"
puts "  %8s %14s %12s %12s" % [ "clients", "orders/s", "median ms", "per fsync" ]
[ 1, 8, 64, 256 ].each do |clients|
  Dir.mktmpdir do |dir|
    calls = 0
    sequencer = Exchange::Sequencer.new(dir)
    sequencer.instance_variable_get(:@journal).define_singleton_method(:append) { |batch| calls += 1; super(batch) }
    people(50).each { |command| sequencer.submit(command) }
    calls = 0
    finish = now + 1.5
    times = Array.new(clients) do |i|
      Thread.new do
        mine = []
        while now < finish
          asked = now # not "started": that one belongs to all threads
          sequencer.submit(order(i % 50 + 1))
          mine << now - asked
        end
        mine
      end
    end.flat_map(&:value).sort
    sequencer.close
    puts "  %8d %14s %12.2f %12.1f" % [ clients, number(times.size / 1.5), times[times.size / 2] * 1000, times.size.fdiv(calls) ]
  end
end

puts "\nStarting again after #{number(commands.size)} commands"
Dir.mktmpdir do |dir|
  File.write(Exchange::Snapshot.journal(dir), commands.map { |command| Exchange::Journal.line(command) }.join)
  started = now
  whole = Exchange::Snapshot.recover(dir)[0]
  replay = now - started
  Exchange::Snapshot.take(dir)
  started = now
  short = Exchange::Snapshot.recover(dir)[0]
  puts "  the whole journal: %.2f s    from a snapshot: %.2f s    the same: %s" % [ replay, now - started, whole.fingerprint == short.fingerprint ]
end
