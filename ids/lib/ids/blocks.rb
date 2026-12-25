module Ids
  # The other way: the database counts, but in big steps. A server takes a thousand
  # numbers at once and gives them out from memory. Short numbers without gaps in
  # normal times, and no clock at all. The price: they are not in order across
  # servers, and a server that dies takes the rest of its block with it.
  class Blocks
    def initialize(db, name, size: 1000)
      @db, @name, @size = db, name, size
      @next, @end = 0, 0
      @lock = Mutex.new
      @db.exec_params("INSERT INTO blocks (name, next) VALUES ($1, 1) ON CONFLICT DO NOTHING", [ name ])
    end

    def next_id
      @lock.synchronize do
        refill if @next == @end
        @next += 1
        @next - 1
      end
    end

    private

    # One statement, so the row lock makes two servers take turns.
    def refill
      @end = @db.exec_params("UPDATE blocks SET next = next + $2::bigint WHERE name = $1 RETURNING next", [ @name, @size ]).getvalue(0, 0).to_i
      @next = @end - @size
    end
  end
end
