module Transactions
  # One shard of the bank: its accounts, the locks it gave, and what it promised. Every
  # change is a journal record, applied the same way now and when replayed after a crash.
  # Whoever drives it must wait for the journal before answering.
  class Shard
    attr_reader :index, :journal

    def initialize(index, shards, journal, clock: -> { Transactions.now })
      @index = index
      @journal = journal
      @clock = clock
      @balances = {}
      @closed = Set.new
      @locks = {} # account => transaction
      @prepared = {} # transaction => {ops:, at:, read_only:}
      @outcomes = {} # transaction => "commit" or "abort"
      @steps = {} # saga step => its result
      @ledger = [] # [transaction or step, account, amount], what really moved
      journal.records.each { |record| apply(record) }
      return unless @balances.empty?

      mine = ACCOUNTS.select { |account| Transactions.shard_of(account, shards) == index }
      record("t" => "open", "accounts" => mine.to_h { |account| [ account, START ] }, "closed" => CLOSED & mine)
    end

    # Phase one: can you do this, and promise to keep it possible until I say? A yes is a
    # promise that survives a crash: the accounts stay locked until the coordinator decides.
    #
    # A held account: wait-die. A transaction older than the holder may wait ("wait":
    # whoever drives this asks again when something is released); a younger one is a no
    # at once. Waits go only from old to young, so never in a circle. And a transaction
    # that keeps being retried with its first age becomes the oldest, so it can't starve.
    def prepare(tx, ops, born: nil)
      check_name(tx)
      unless ops.is_a?(Array) && ops.size.between?(1, 100) && ops.all? { |op| op.is_a?(Array) && op.size == 2 && @balances.key?(op[0]) && amount?(op[1], zero: true) }
        raise Refused.new("invalid", "ops are [account, amount] pairs of this shard")
      end
      return yes(ops) if @prepared.key?(tx) || @outcomes[tx] == "commit"
      return no(tx, "it was aborted already") if @outcomes[tx] == "abort"

      if (held = ops.map(&:first).find { |account| @locks.key?(account) })
        holder = @prepared[@locks[held]][:born]
        return { "vote" => "wait", "reason" => "#{held} is held by a younger transaction" } if born && holder && born < holder

        return no(tx, "#{held} is held by another transaction")
      end
      sums = ops.each_with_object(Hash.new(0)) { |(account, amount), all| all[account] += amount }
      if (closed = sums.find { |account, amount| amount.positive? && @closed.include?(account) })
        return no(tx, "#{closed[0]} is closed")
      end
      if (short = sums.find { |account, amount| @balances[account] + amount < 0 })
        return no(tx, "#{short[0]} has too little")
      end

      if sums.values.all?(&:zero?)
        # Only reading: nothing to remember after a crash, the locks are enough.
        hold(tx, ops, read_only: true, born:)
      else
        record({ "t" => "prepare", "tx" => tx, "ops" => ops, "born" => born }.compact)
      end
      yes(ops)
    end

    # Waited, and the account is still held.
    def refuse(tx, reason) = no(tx, reason)

    def commit(tx)
      check_name(tx)
      return {} if @outcomes[tx] == "commit"

      prepared = @prepared[tx] or raise Refused.new("not_prepared", "#{tx} wasn't prepared here")
      prepared[:read_only] ? release(tx, "commit") : record("t" => "commit", "tx" => tx)
      {}
    end

    # Also for a transaction never seen: a prepare that comes later must be a no.
    def abort(tx)
      check_name(tx)
      raise Refused.new("committed", "#{tx} was committed here") if @outcomes[tx] == "commit"

      if (prepared = @prepared[tx])
        prepared[:read_only] ? release(tx, "abort") : record("t" => "abort", "tx" => tx)
      else
        @outcomes[tx] = "abort" # forgotten after a crash; then presumed abort covers it
      end
      {}
    end

    # A saga's step: done at once, and once. Asked again, the same answer. A compensation
    # may not fail for a closed account: it gives back what was taken.
    def step(id, account, amount, compensation: false)
      check_name(id)
      raise Refused.new("invalid", "a step is an account of this shard and an amount") unless @balances.key?(account) && amount?(amount)
      return @steps[id] if @steps.key?(id)
      raise Refused.new("busy", "#{account} is held by #{@locks[account]}") if @locks.key?(account)

      result = if !compensation && amount.positive? && @closed.include?(account) then { "ok" => false, "reason" => "#{account} is closed" }
      elsif @balances[account] + amount < 0 then { "ok" => false, "reason" => "#{account} has too little" }
      else { "ok" => true }
      end
      record("t" => "step", "id" => id, "account" => account, "amount" => amount, "result" => result)
      result
    end

    # A request as it comes over the wire.
    def handle(request)
      case request["api"]
      when "prepare" then prepare(request["tx"], request["ops"], born: request["born"].is_a?(Numeric) ? request["born"].to_f : nil)
      when "commit" then commit(request["tx"])
      when "abort" then abort(request["tx"])
      when "step" then step(request["id"], request["account"], request["amount"], compensation: request["compensation"] == true)
      when "status" then status
      when "ledger" then { "ledger" => ledger }
      else raise Refused, "unknown_api"
      end
    end

    # Promised, and still not told what was decided.
    def in_doubt(age) = @prepared.select { |_, prepared| @clock.() - prepared[:at] >= age }.keys

    def ledger = @ledger.dup
    def balances = @balances.dup

    def status
      now = @clock.()
      { "index" => @index, "balances" => @balances, "closed" => @closed.to_a.sort, "locks" => @locks,
        "prepared" => @prepared.map { |tx, prepared| { "tx" => tx, "ops" => prepared[:ops], "age" => (now - prepared[:at]).round(1), "read_only" => prepared[:read_only] } } }
    end

    private

    def record(record)
      @journal.append(record)
      apply(record)
    end

    def apply(record)
      case record["t"]
      when "open"
        @balances.merge!(record["accounts"])
        @closed.merge(record["closed"])
      when "prepare" then hold(record["tx"], record["ops"], read_only: false, born: record["born"])
      when "commit"
        @prepared[record["tx"]][:ops].each do |account, amount|
          next if amount.zero?

          @balances[account] += amount
          @ledger << [ record["tx"], account, amount ]
        end
        release(record["tx"], "commit")
      when "abort" then release(record["tx"], "abort")
      when "step"
        @steps[record["id"]] = record["result"]
        return unless record["result"]["ok"]

        @balances[record["account"]] += record["amount"]
        @ledger << [ record["id"], record["account"], record["amount"] ]
      end
    end

    def hold(tx, ops, read_only:, born:)
      @prepared[tx] = { ops:, at: @clock.(), read_only:, born: }
      ops.each { |account, _| @locks[account] = tx }
    end

    def release(tx, outcome)
      prepared = @prepared.delete(tx)
      prepared&.fetch(:ops)&.each { |account, _| @locks.delete(account) }
      @outcomes[tx] = outcome
    end

    def yes(ops) = { "vote" => "yes", "balances" => ops.map(&:first).uniq.to_h { |account| [ account, @balances[account] ] } }

    def no(tx, reason)
      @outcomes[tx] = "abort"
      { "vote" => "no", "reason" => reason }
    end

    def check_name(name)
      raise Refused.new("invalid", "a name is 1 to 100 of A-Z, a-z, 0-9, _ - ~ :") unless name.is_a?(String) && name.match?(/\A[\w~:-]{1,100}\z/)
    end

    def amount?(amount, zero: false) = amount.is_a?(Integer) && amount.abs <= 1_000_000_000 && (zero || !amount.zero?)
  end
end
