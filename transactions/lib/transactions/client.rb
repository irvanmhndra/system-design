module Transactions
  # Asks the coordinator, and asks again with the same id until there is an answer: a
  # transfer happens once however often it is asked for.
  class Client
    class Unknown < StandardError; end

    def initialize(address, timeout: 10)
      @line = Line.new(*Transactions.address(address), timeout: 4)
      @timeout = timeout
    end

    def transfer(mode, from, to, amount, id: "t-#{SecureRandom.hex(8)}")
      ask({ "api" => "transfer", "id" => id, "mode" => mode, "from" => from, "to" => to, "amount" => amount })
    end

    def audit = ask({ "api" => "audit" })
    def close = @line.close

    private

    def ask(request)
      give_up_at = Transactions.now + @timeout
      loop do
        begin
          return @line.call(request)
        rescue Refused => e
          raise unless e.code == "in_progress"
        rescue *Connection::FAILURES
          nil
        end
        raise Unknown, "no answer within #{@timeout} s" if Transactions.now > give_up_at

        sleep 0.05
      end
    end
  end
end
