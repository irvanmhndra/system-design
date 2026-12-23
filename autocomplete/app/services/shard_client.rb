# Asks several shards at once and waits for all, in one thread with IO.select.
#
# The slowest shard decides how long the whole search takes, and any machine is
# slow now and then. So when a node hasn't answered after a few milliseconds
# (HEDGE_MS, more than nearly every answer takes), another replica gets the same
# question, and the first answer wins. That costs little, because few questions
# get that far. When many do, everything is slow, and asking twice would make it
# worse: a budget allows one extra question for every ten.
class ShardClient
  EJECT_SECONDS = 1.0
  BUDGET = 20.0
  EARNED = 0.1

  Attempt = Struct.new(:shard, :address, :socket, :buffer, :reused)

  attr_reader :stats

  def initialize
    @lock = Mutex.new
    @idle = Hash.new { |hash, address| hash[address] = [] }
    @avoid = {}
    @budget = BUDGET
    @ids = 0
    @stats = Hash.new(0)
  end

  # replicas: { shard => [address, ...] }. Returns { shard => rows }; a shard that
  # nobody answered for in time is missing.
  def ask(replicas, version:, prefix:, limit:)
    id = @lock.synchronize do
      @budget = [ @budget + EARNED, BUDGET ].min
      @ids += 1
    end
    line = JSON.generate({ id:, v: version, p: prefix, k: limit }) << "\n"
    waiting = replicas.transform_values { |addresses| in_order(addresses) }
    answers = {}
    open = []
    waiting.each_key { |shard| try_next(shard, waiting, line, open) }

    started = Typeahead.now
    deadline = started + Typeahead.settings.timeout_ms / 1000.0
    hedge_at = started + Typeahead.settings.hedge_ms / 1000.0
    while open.any?
      now = Typeahead.now
      break if now >= deadline

      if hedge_at && now >= hedge_at
        hedge_at = nil
        open.dup.each { |slow| hedge(slow, waiting, line, open) }
      end
      ready, = IO.select(open.map(&:socket), nil, nil, [ (hedge_at || deadline) - now, 0 ].max)
      Array(ready).each do |socket|
        attempt = open.find { |a| a.socket.equal?(socket) } or next # its shard was answered just now
        receive(attempt, id, answers, waiting, line, open)
      end
    end
    open.each { |attempt| avoid(attempt.address) }
    answers
  ensure
    # Still waiting for an answer that nobody will read. Such a connection can't
    # be used again: the next question would get this one's answer.
    open&.each { |attempt| attempt.socket.close }
  end

  private

  # Random, so that the replicas share the work; the ones in trouble last.
  def in_order(addresses)
    now = Typeahead.now
    addresses.shuffle.partition { |address| @avoid.fetch(address, 0) < now }.flatten
  end

  def avoid(address) = @avoid[address] = Typeahead.now + EJECT_SECONDS

  # Sends the question to the next replica that takes it.
  def try_next(shard, waiting, line, open)
    while (address = waiting[shard].shift)
      return true if send_to(shard, address, line, open)
    end
    false
  end

  def send_to(shard, address, line, open, fresh: false)
    socket = fresh ? nil : @lock.synchronize { @idle[address].pop }
    reused = !socket.nil?
    socket ||= connect(address)
    socket.write(line)
    open << Attempt.new(shard, address, socket, +"", reused)
  rescue SystemCallError, IOError
    socket&.close
    return send_to(shard, address, line, open, fresh: true) if reused # the node was restarted since

    avoid(address)
    nil
  end

  def connect(address)
    host, port = address.split(":")
    Socket.tcp(host, port.to_i, connect_timeout: Typeahead.settings.timeout_ms / 2000.0).tap do |socket|
      socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    end
  end

  def hedge(slow, waiting, line, open)
    return if waiting[slow.shard].empty?
    return unless @lock.synchronize { @budget >= 1 && (@budget -= 1) }

    @lock.synchronize { @stats[:hedged] += 1 }
    try_next(slow.shard, waiting, line, open)
  end

  def receive(attempt, id, answers, waiting, line, open)
    chunk = attempt.socket.read_nonblock(65_536, exception: false)
    return if chunk == :wait_readable
    raise EOFError if chunk.nil?

    attempt.buffer << chunk
    return unless attempt.buffer.end_with?("\n")

    answer = JSON.parse(attempt.buffer)
    raise IOError, "an answer to another question" unless answer["id"] == id

    open.delete(attempt)
    @lock.synchronize { @idle[attempt.address] << attempt.socket }
    # A replica that is a version behind (or ahead): ask another one.
    return elsewhere(attempt.shard, waiting, line, open) unless answer["r"]

    answers[attempt.shard] = answer["r"]
    late = open.select { |other| other.shard == attempt.shard }
    late.each do |other|
      avoid(other.address)
      other.socket.close
    end
    open.reject! { |other| other.shard == attempt.shard }
  rescue SystemCallError, IOError, JSON::ParserError
    attempt.socket.close
    open.delete(attempt)
    return if attempt.reused && send_to(attempt.shard, attempt.address, line, open, fresh: true)

    avoid(attempt.address)
    elsewhere(attempt.shard, waiting, line, open)
  end

  def elsewhere(shard, waiting, line, open)
    try_next(shard, waiting, line, open) unless open.any? { |other| other.shard == shard }
  end
end
