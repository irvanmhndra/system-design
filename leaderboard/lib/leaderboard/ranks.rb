module Leaderboard
  # Who is where, in Redis. A board is split over several sorted sets by a hash of
  # the player, so that it can live on several servers. All questions are still
  # answered exactly:
  #
  #   rank      how many are above me in each part, added up
  #   top 10    the top 10 of each part, merged
  #   around    the neighbours in each part, merged
  #
  # Keys carry a generation. A rebuild fills a new one next to the old one, and then
  # `generation` is switched over.
  class Ranks
    PARTS = 4
    # Only if `building` is still there. If it isn't, Redis was lost while we filled it,
    # and with it the first part of what we wrote.
    SWITCH = <<~LUA
      if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end
      redis.call('RENAME', KEYS[1], KEYS[2])
      return 1
    LUA
    KEEP = { "day" => 3 * 86_400, "week" => 15 * 86_400 }.freeze

    def initialize(url, prefix: "lb", parts: PARTS)
      @redis = RedisClient.config(url:, timeout: 1, reconnect_attempts: 1).new_pool(size: 16, timeout: 2)
      @prefix, @parts = prefix, parts
    end

    # entries: [[board, player, value]]. GT: only upwards. So it doesn't matter in which
    # order two updates arrive, or how often.
    def put(entries, into: nil)
      into ||= redis { |it| it.call("MGET", key("generation"), key("building")) }.compact
      return if into.empty? || entries.empty? # a rebuild will read it from Postgres

      redis do |it|
        it.pipelined do |pipe|
          into.each do |generation|
            entries.group_by { |board, player, _| part(generation, board, player) }.each do |set, group|
              pipe.call("ZADD", set, "GT", group.flat_map { |_, player, value| [ value, player ] })
              seconds = KEEP[group[0][0][/\A[a-z]+/]] and pipe.call("EXPIRE", set, seconds)
            end
          end
        end
      end
    end

    def top(board, count) = merge(board) { |pipe, set| pipe.call("ZRANGE", set, 0, count - 1, "REV", "WITHSCORES") }.first(count).then { number(_1) }

    def rank(board, player)
      value = value_of(board, player) or return
      row(player, value, above(board, value) + 1)
    end

    # `count` above and below. Each part may hold all of them, so ask each for that many.
    def around(board, player, count)
      value = value_of(board, player) or return
      upper = merge(board) { |pipe, set| pipe.call("ZRANGE", set, "(#{value}", "+inf", "BYSCORE", "LIMIT", 0, count, "WITHSCORES") }.last(count)
      lower = merge(board) { |pipe, set| pipe.call("ZRANGE", set, value, "-inf", "BYSCORE", "REV", "LIMIT", 0, count + 1, "WITHSCORES") }
      lower = lower.reject { |name, _| name == player }.first(count)
      rows = upper + [ [ player, value ] ] + lower
      ranks = rows.map(&:last).uniq.to_h { |it| [ it, above(board, it) + 1 ] }
      rows.map { |name, points| row(name, points, ranks[points]) }
    end

    # Friends are few: ask for their values and sort here.
    def among(board, players)
      generation = current
      found = players.uniq.group_by { |player| part(generation, board, player) }.flat_map do |set, group|
        group.zip(redis { |it| it.call("ZMSCORE", set, group) }).select(&:last)
      end
      number(found.sort_by { |player, value| [ -value, player ] })
    end

    def size(board) = each_part(board) { |pipe, set| pipe.call("ZCARD", set) }.sum

    def ready? = !redis { |it| it.call("GET", key("generation")) }.nil?

    # First say that a new generation is being built, then read Postgres. A writer
    # commits to Postgres first and looks for `building` afterwards. So either it sees
    # the new generation and writes to it, or its points are already in Postgres when
    # we begin to read.
    def rebuild
      fresh = SecureRandom.hex(4)
      redis { |it| it.call("SET", key("building"), fresh) }
      yield ->(entries) { put(entries, into: [ fresh ]) }
      done = redis { |it| it.call("EVAL", SWITCH, 2, key("building"), key("generation"), fresh) }
      raise Unavailable, "Redis was lost during the rebuild" if done.zero?

      forget_all_but(fresh)
    end

    private

    def key(*names) = [ @prefix, *names ].join(":")
    def part(generation, board, player) = key(generation, board, Zlib.crc32(player) % @parts)
    def current = redis { |it| it.call("GET", key("generation")) } || raise(Unavailable, "the ranks are being rebuilt")

    # 1, 2, 2, 4: the same value is the same rank, as in `rank`.
    def number(sorted)
      values = sorted.map(&:last)
      sorted.map { |player, value| row(player, value, values.index(value) + 1) }
    end

    def row(player, value, rank) = { rank:, player:, points: Value.points(value) }

    def each_part(board, &ask)
      generation = current
      redis { |it| it.pipelined { |pipe| @parts.times { |number| ask.(pipe, key(generation, board, number)) } } }
    end

    def merge(board, &ask) = each_part(board, &ask).flatten(1).sort_by { |player, value| [ -value, player ] }

    def value_of(board, player)
      generation = current
      redis { |it| it.call("ZSCORE", part(generation, board, player), player) }&.to_i
    end

    def above(board, value) = each_part(board) { |pipe, set| pipe.call("ZCOUNT", set, "(#{value}", "+inf") }.sum

    def forget_all_but(generation)
      redis do |it|
        it.scan("MATCH", key("*")) do |name|
          it.call("UNLINK", name) unless name == key("generation") || name == key("building") || name.start_with?(key(generation, ""))
        end
      end
    end

    def redis(&)
      @redis.with(&)
    rescue RedisClient::Error, ConnectionPool::TimeoutError => error
      raise Unavailable, error.message
    end
  end
end
