require "rails_helper"

RSpec.describe Gateway do
  def answer(socket, rows, after: 0)
    while (line = socket.gets)
      sleep after
      socket.write(JSON.generate({ id: JSON.parse(line)["id"], r: rows }) << "\n")
    end
  rescue IOError, SystemCallError
    nil
  end

  # A version 1 with one shard, for fake nodes.
  def serve_one_shard(shards: 1)
    Typeahead.settings.shards = shards
    starts = [ "a", "m" ].first(shards)
    Snapshot.create!(state: "ready", phrases: 1, shards: starts.map { |from| { from: } })
    Serving.row.update!(active_id: 1)
  end

  after { (@fakes || []).each(&:close) }

  it "merges the shards a prefix touches" do
    Typeahead.settings.shards = 3
    searched((1..60).to_h { |i| [ "s#{i.to_s.rjust(2, '0')}", i ] })
    nodes
    publish
    expect(Snapshot.last.shards.count { |shard| shard["phrases"].positive? }).to eq(3)
    expect(suggest("s", 4)).to eq(%w[s60 s59 s58 s57])
    expect(suggest("s1", 2)).to eq(%w[s19 s18])
    expect(suggest("x")).to eq([])
  end

  it "asks a second replica when the first is slow, and leaves the slow one alone for a while" do
    serve_one_shard
    Typeahead.settings.hedge_ms = 20
    Typeahead.settings.timeout_ms = 2000
    asked = Queue.new
    fake_node(0) { |socket| asked << :slow; answer(socket, [ [ "slow", 1 ] ], after: 1.9) }
    fake_node(0) { |socket| answer(socket, [ [ "fast", 1 ] ]) }
    started = Typeahead.now
    20.times { |i| expect(suggest("p#{i}")).to eq([ "fast" ]) }
    expect(Typeahead.now - started).to be < 1.5
    expect(asked.size).to be <= 1
    expect(Gateway.instance.client.stats[:hedged]).to be <= 1
  end

  it "doesn't give the late answer of one question to the next" do
    serve_one_shard
    Typeahead.settings.timeout_ms = 40
    fake_node(0) do |socket|
      while (line = socket.gets)
        question = JSON.parse(line)
        sleep 0.08 if question["p"] == "first"
        socket.write(JSON.generate({ id: question["id"], r: [ [ question["p"], 1 ] ] }) << "\n")
      end
    rescue SystemCallError
      nil
    end
    expect(Gateway.instance.suggest("first", 1)).to have_attributes(suggestions: [], complete: false)
    sleep 0.1
    expect(suggest("second")).to eq([ "second" ])
  end

  it "stops asking twice when everything is slow" do
    serve_one_shard
    Typeahead.settings.hedge_ms = 1
    Typeahead.settings.timeout_ms = 1000
    2.times { fake_node(0) { |socket| answer(socket, [ [ "x", 1 ] ], after: 0.01) } }
    100.times { |i| suggest("p#{i}") }
    expect(Gateway.instance.client.stats[:hedged]).to be_between(20, 31) # 20 saved up, and one for every ten
  end

  it "uses the other replica when one is gone, and a node again after its restart" do
    Typeahead.settings.shards = 1
    searched({ tea: 1 })
    first, second = nodes(replicas: 2)
    publish
    10.times { |i| suggest("t#{i}") } # connections to both
    first.close
    20.times { |i| expect(Gateway.instance.suggest("te#{i}", 1).complete).to be(true) }
    expect(suggest("te")).to eq([ "tea" ])
    second.close
    expect(Gateway.instance.suggest("tea", 1)).to have_attributes(suggestions: [], complete: false)
    node(0)
    expect(suggest("tea")).to eq([ "tea" ]) # and the empty answer wasn't kept
  end

  it "connects again when a kept connection turns out to be dead" do
    serve_one_shard
    fake_node(0) do |socket| # one answer for each connection
      socket.write(JSON.generate({ id: JSON.parse(socket.gets)["id"], r: [ [ "x", 1 ] ] }) << "\n")
      socket.close
    end
    5.times { |i| expect(Gateway.instance.suggest("p#{i}", 1)).to have_attributes(suggestions: [ "x" ], complete: true) }
  end

  it "has nodes that say so when they don't have a version" do
    searched({ tea: 1 })
    nodes
    version = publish.id
    ask = ->(v) { @nodes.map { |node| node.answer({ "id" => 7, "v" => v, "p" => "t", "k" => 5 }) } }
    expect(ask.call(version)).to include({ id: 7, r: [ [ "tea", be_within(0.1).of(1) ] ] })
    expect(ask.call(version + 1)).to all(eq({ id: 7, e: "unknown_version" }))
  end

  it "gives the shards that answer when another one is away" do
    serve_one_shard(shards: 2)
    fake_node(0) { |socket| answer(socket, [ [ "a", 1 ] ]) }
    fake_node(1) { |socket| socket.close }
    expect(Gateway.instance.suggest("", 5)).to have_attributes(suggestions: [ "a" ], complete: false)
  end

  it "looks for a newer version when nobody has the one it knows" do
    Typeahead.settings.shards = 1
    Typeahead.settings.refresh_seconds = 60
    searched({ tea: 1 })
    nodes
    publish
    expect(suggest("t")).to eq([ "tea" ])
    searched({ toast: 5 })
    2.times { publish }
    @nodes.each(&:sync) # version 1 is gone now
    expect(suggest("to")).to eq([ "toast" ])
  end

  it "goes on without Postgres" do
    Typeahead.settings.shards = 1
    searched({ tea: 1 })
    nodes
    publish
    expect(suggest("t")).to eq([ "tea" ])
    allow(Serving).to receive(:row).and_raise(ActiveRecord::ConnectionNotEstablished)
    expect(suggest("te")).to eq([ "tea" ])
  end

  it "never mixes versions, while versions change under load" do
    Typeahead.settings.shards = 3
    words = ("a".."z").to_a
    generation = ->(n) { words.to_h { |w| [ "p#{w}#{n}", 1 + (w.ord * n) % 13 ] } }
    searched(generation.call(1))
    nodes(replicas: 2)
    publish
    stop = false
    askers = Array.new(4) do |t|
      Thread.new do
        seen = []
        until stop
          result = Gateway.instance.suggest("p", 10)
          seen << [ result.version, result.suggestions, result.complete ]
          Gateway.instance.instance_variable_set(:@cache, LruCache.new(10)) if t.zero?
          sleep 0.001
        end
        seen
      end
    end
    expected = { 1 => best(generation.call(1).to_a, "p", 10).map(&:first) }
    (2..8).each do |n|
      Phrase.delete_all
      searched(generation.call(n))
      expected[publish.id] = best(generation.call(n).to_a, "p", 10).map(&:first)
      sleep 0.05
    end
    stop = true
    seen = askers.flat_map(&:value)
    expect(seen.map(&:first).uniq.size).to be > 3
    expect(seen.reject(&:last)).to eq([])
    seen.uniq.each { |version, suggestions, _| expect(suggestions).to eq(expected[version]) }
  end
end
