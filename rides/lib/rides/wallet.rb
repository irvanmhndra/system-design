module Rides
  # Takes the fare. A charge has a key, the trip, and a second charge with the same key
  # changes nothing: the worker that asked may die before it hears the answer, and then
  # the engine has the charge done again.
  class Wallet
    def initialize(journal)
      @journal = journal
      @charges = {}
      journal.records.each { |record| @charges[record["key"]] = record }
      @again = 0
    end

    def charge(key, rider, amount)
      unless key.is_a?(String) && rider.is_a?(String) && amount.is_a?(Integer) && amount.positive?
        raise Refused.new("bad_request", "a charge is a key, a rider and an amount")
      end

      if (done = @charges[key])
        raise Refused.new("conflict", "#{key} was charged #{done['amount']}, not #{amount}") unless done.values_at("rider", "amount") == [ rider, amount ]

        @again += 1
        return { "charged" => amount, "again" => true }
      end

      record = { "key" => key, "rider" => rider, "amount" => amount, "at" => Rides.clock }
      @journal.append(record)
      @charges[key] = record
      { "charged" => amount, "again" => false }
    end

    def handle(request)
      case request["api"]
      when "charge" then charge(*request.values_at("key", "rider", "amount"))
      when "ledger" then { "charges" => charges.last(20).reverse, "count" => @charges.size, "total" => total, "asked_again" => @again }
      when "charges" then { "charges" => charges }
      else raise Refused, "unknown_api"
      end
    end

    def charges = @charges.values
    def total = @charges.sum { |_, charge| charge["amount"] }
  end
end
