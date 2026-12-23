RSpec.configure do |config|
  defaults = nil
  config.before(:suite) do
    defaults = Typeahead.settings.dup
    defaults.snapshot_dir = Rails.root.join("tmp/snapshots", ActiveRecord::Base.connection_db_config.database).to_s
    defaults.min_count = 1
    defaults.refresh_seconds = 0
  end
  config.before do
    Typeahead.settings = defaults.dup
    Gateway.instance_variable_set(:@instance, nil)
  end
  config.after do
    (@nodes || []).each(&:close)
    ActiveRecord::Base.connection.execute("TRUNCATE phrases, phrase_counts, count_batches, blocked_terms, serving, nodes, snapshots RESTART IDENTITY CASCADE")
    cursor = "0"
    loop do
      cursor, keys = Typeahead.redis.call("SCAN", cursor, "MATCH", "#{Typeahead.settings.prefix}*", "COUNT", 1000)
      Typeahead.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Typeahead.settings.snapshot_dir)
  end
end

module TypeaheadHelpers
  # The plain way to do what the trie does: look at everything.
  def best(entries, prefix, limit)
    entries.select { |text, _| text.b.start_with?(prefix.b) }.sort_by { |text, score| [ -score, text.b ] }.first(limit)
  end

  def random_entries(random, count, alphabet: %w[a b c é ß 日 ðŸ™‚] + [ " " ])
    Array.new(count) { Array.new(random.rand(1..8)) { alphabet.sample(random:) }.join }.uniq.map { |text| [ text, random.rand(1..20).to_f ] }
  end

  # Searches of this hour, all by different people, straight into Postgres.
  def searched(counts, hour: Time.now.utc.beginning_of_hour) = SearchLog.add(SecureRandom.uuid, hour, counts.map { |text, count| [ text.to_s, count, count ] })

  # Real nodes on real sockets, in threads of this process.
  def node(shard)
    ShardNode.new(shard:, port: 0).tap do |node|
      node.start
      node.sync
      (@nodes ||= []) << node
    end
  end

  def nodes(replicas: 1) = Array.new(replicas) { Array.new(Typeahead.settings.shards) { |shard| node(shard) } }.flatten

  def publish
    snapshot = SnapshotBuilder.run
    @nodes.each(&:sync)
    Serving.advance
    snapshot
  end

  # A node that takes questions and does with them what the block says.
  def fake_node(shard, versions: [ 1 ], &block)
    server = TCPServer.new("127.0.0.1", 0)
    address = "127.0.0.1:#{server.addr[1]}"
    Node.create!(address:, shard:, versions:, seen_at: 1.second.from_now)
    @fakes = (@fakes || []) << server
    Thread.new do
      loop do
        socket = server.accept
        Thread.new { block.call(socket) }
      end
    rescue IOError
      nil
    end
    address
  end

  def suggest(prefix, limit = 8) = Gateway.instance.suggest(prefix, limit).suggestions

  # N threads released at the same moment.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          yield index
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |config| config.include TypeaheadHelpers }
