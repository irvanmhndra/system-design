# bin/node: one shard of the phrases in memory, answered over TCP, one line of
# JSON each way:
#
#   {"id":7,"v":12,"p":"new y","k":15}   →  {"id":7,"r":[["new york",812.5],...]}
#   {"id":8,"v":3,"p":"n","k":15}        →  {"id":8,"e":"unknown_version"}
#
# The version is in every question. A node that doesn't have it says so, instead
# of answering from another one.
class ShardNode
  SYNC_SECONDS = 0.3
  LONGEST_LINE = 4096

  attr_reader :port

  def initialize(shard:, port:, host: "127.0.0.1")
    @shard = shard
    @host = host
    @server = TCPServer.new(host, port)
    @port = @server.addr[1]
    @sockets = Set.new
    @lock = Mutex.new
    @tries = {} # version => Trie; replaced as a whole, never changed, so reading needs no lock
  end

  def address = "#{@host}:#{@port}"
  def versions = @tries.keys

  def run
    stop = false
    %w[INT TERM].each { |signal| trap(signal) { stop = true } }
    log "shard #{@shard} on #{address}"
    start
    until stop
      sync_safely
      sleep SYNC_SECONDS
    end
    # Say goodbye first, so that nobody new comes, then finish.
    Rails.application.executor.wrap { Node.where(address:).delete_all }
    sleep Typeahead.settings.refresh_seconds * 2
    close
    log "stopped"
  end

  def start
    @accepting = Thread.new do
      loop do
        socket = @server.accept
        socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        @lock.synchronize { @sockets << socket }
        Thread.new { serve(socket) }
      end
    rescue IOError, Errno::EBADF
      nil # closed
    end
  end

  def close
    @server.close
    @accepting&.join
    @lock.synchronize { @sockets.dup }.each(&:close)
  end

  # Loads the versions that are needed, drops the others, and tells everybody
  # what is here. The row is also the sign of life.
  def sync
    wanted = Serving.row.versions
    error = nil
    loaded = wanted.filter_map do |version|
      [ version, @tries[version] || load(version) ]
    rescue Trie::Corrupt, SystemCallError => e
      error = "version #{version}: #{e.message}"
      log error unless @error == error
      nil
    end.to_h
    @error = error
    @tries = loaded.freeze
    Node.connection.exec_update(<<~SQL, "seen", [ address, @shard, PG::TextEncoder::Array.new.encode(versions), error ])
      INSERT INTO nodes (address, shard, versions, error, seen_at) VALUES ($1, $2, $3::bigint[], $4, now())
      ON CONFLICT (address) DO UPDATE SET shard = EXCLUDED.shard, versions = EXCLUDED.versions, error = EXCLUDED.error, seen_at = now()
    SQL
  end

  def answer(question)
    trie = @tries[question["v"]] or return { id: question["id"], e: "unknown_version" }
    { id: question["id"], r: trie.top(question["p"], question["k"]) }
  end

  private

  # Without Postgres it goes on answering with what it has.
  def sync_safely
    Rails.application.executor.wrap { sync }
  rescue StandardError => e
    log "sync: #{e.class}: #{e.message.lines.first&.strip}"
  end

  def load(version)
    # A version may have had fewer shards than there are nodes now.
    shard = Snapshot.find(version).shards[@shard]
    return Trie.new(Trie.build([], top: 1)) unless shard

    started = Typeahead.now
    trie = Trie.load(Snapshot.file(version, @shard), sha256: shard["sha256"])
    log "loaded version #{version}: #{trie.size} phrases, #{trie.bytesize / 1024} KB in #{((Typeahead.now - started) * 1000).round} ms"
    trie
  end

  def serve(socket)
    while (line = socket.gets("\n", LONGEST_LINE))
      socket.write(JSON.generate(answer(JSON.parse(line))) << "\n")
    end
  rescue IOError, SystemCallError
    nil # the other side is gone
  rescue JSON::ParserError, TypeError, NoMethodError => e
    log "nonsense on a connection: #{e.class}"
  ensure
    @lock.synchronize { @sockets.delete(socket) }
    socket.close
  end

  def log(message)
    $stdout.puts("#{Time.now.strftime('%H:%M:%S.%L')} node #{@shard}/#{@port}: #{message}")
    $stdout.flush
  end
end
