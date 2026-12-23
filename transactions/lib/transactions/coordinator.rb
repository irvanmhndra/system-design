module Transactions
  # Moves money between shards, in one of two ways.
  #
  # Two-phase commit: ask every shard to promise (prepare), and only when all said yes,
  # write "commit" to the disk. That line is the moment it happened. Then tell them.
  # If this process dies after the promises and before that line, the shards wait with
  # the accounts locked until it is back: that is what 2PC costs.
  #
  # Saga: take the money (debit), then give it (credit); if the credit fails, give it
  # back (refund). Nothing is ever locked, but between the steps the money is nowhere,
  # and others can see that.
  #
  # Nothing here runs by itself: whoever drives it calls resend! and resume now and then.
  class Coordinator
    MODES = %w[2pc saga].freeze

    def initialize(journal, shards, call:, failpoint: ->(_) { }, pause: -> { sleep 0.05 })
      @journal = journal
      @shards = shards
      @call = call # (shard, request) -> answer; raises Unreachable or Refused
      @failpoint = failpoint
      @pause = pause
      @lock = Mutex.new
      @committed = {} # transaction => shards, only once on the disk
      @done = Set.new # every shard heard of the commit
      @outcomes = {} # transfer => what the client was or will be told
      @running = {} # transaction => {id:, phase:, ...}
      @aborted = Set.new # a shard asked about it while the votes came in
      @active = Set.new # transfers being worked on
      @sagas = {} # transfer => its first record, until it ends
      @recent = []
      journal.records.each { |record| apply(record) }
      # Committed, and maybe not every shard knows: tell them again. Everything else that
      # was going on is aborted, by not being written down.
      @pending = @committed.filter_map { |tx, list| [ tx, true, list ] unless @done.include?(tx) }
    end

    def transfer(request)
      id, mode, from, to, amount = check(request)
      @lock.synchronize do
        return @outcomes[id] if @outcomes.key?(id) # asked again: the same answer
        raise Refused.new("in_progress", "#{id} is still going on; ask again") unless @active.add?(id)
      end
      begin
        if mode == "2pc"
          two_phase(id, [ [ from, -amount ], [ to, amount ] ])
        else
          start = { "t" => "saga", "id" => id, "from" => from, "to" => to, "amount" => amount }
          @journal.wait(@lock.synchronize { write(start) })
          run_saga(start)
        end
      ensure
        @lock.synchronize { @active.delete(id) }
      end
    end

    # The sum of all accounts at one moment: a transaction too, that locks everything,
    # moves nothing, and is then let go. Read-only, so it writes nothing anywhere. It needs
    # all thirty accounts free at once, so it tries again, always as old as the first try.
    def audit(tries: 20)
      id = "audit-#{SecureRandom.hex(4)}"
      born = Time.now.to_f
      tries.times do |i|
        result = two_phase(id, ACCOUNTS.map { |account| [ account, 0 ] }, read: true, born:)
        return result if result["status"] == "read" || i == tries - 1

        @pause.()
      end
    end

    # A shard that promised and heard nothing asks. Not written down means aborted
    # ("presumed abort"); still voting means aborted now, so it can't be committed later.
    def status(tx)
      @lock.synchronize do
        running = @running[tx]
        next "commit" if @committed.key?(tx)
        next "wait" if running && running["phase"] == "deciding" # on its way to the disk
        @aborted << tx if running && running["phase"] == "voting"
        "abort"
      end
    end

    def resend!
      @lock.synchronize { @pending.slice!(0..) }.each { |tx, commit, shards| finish(tx, commit, shards, failpoints: false) }
    end

    def unfinished_sagas = @lock.synchronize { @sagas.keys - @active.to_a }

    def resume(id)
      saga = @lock.synchronize { @active.add?(id) && @sagas[id] } or return
      run_saga(saga)
    ensure
      @lock.synchronize { @active.delete(id) } if saga
    end

    def overview
      @lock.synchronize do
        now = Transactions.now
        { "running" => @running.map { |tx, running| running.except("at").merge("tx" => tx, "age" => (now - running["at"]).round(1)) },
          "sagas" => @sagas.values.map { |saga| saga.slice("id", "from", "to", "amount", "step") },
          "pending" => @pending.map(&:first), "recent" => @recent.last(12).reverse }
      end
    end

    private

    def two_phase(id, ops, read: false, born: Time.now.to_f)
      tx = "#{id}~#{SecureRandom.hex(3)}" # a retry after a crash is another transaction
      by_shard = ops.group_by { |account, _| Transactions.shard_of(account, @shards) }
      @lock.synchronize { @running[tx] = { "id" => id, "phase" => "voting", "shards" => by_shard.keys, "at" => Transactions.now } }
      votes = parallel(by_shard) do |shard, list|
        ask(shard, { "api" => "prepare", "tx" => tx, "ops" => list, "born" => born }) || { "vote" => "no", "reason" => "shard #{shard} doesn't answer" }
      end
      @failpoint.("after_votes") unless read
      refusal = votes.find { |vote| vote["vote"] != "yes" }
      commit = refusal.nil? && !read
      decision = { "t" => "commit", "tx" => tx, "id" => id, "shards" => by_shard.keys }
      seq = @lock.synchronize do
        # Also for a read: that shard let go of its accounts, so its balances may be
        # from another moment than the others'.
        if @aborted.delete?(tx)
          commit = false
          refusal ||= { "reason" => "a shard stopped waiting for the decision" }
        end
        @running[tx]["phase"] = commit ? "deciding" : "aborting"
        if commit
          @journal.append(decision)
        elsif !read
          write("t" => "abort", "tx" => tx, "id" => id, "reason" => refusal["reason"])
        end
      end
      if commit
        @journal.wait(seq)
        @lock.synchronize do
          apply(decision)
          @running[tx]["phase"] = "committing"
        end
        @failpoint.("after_decision")
      end
      finish(tx, commit, by_shard.keys)
      return @lock.synchronize { @outcomes[id] } unless read
      return { "status" => "aborted", "reason" => refusal["reason"] } if refusal

      balances = votes.map { |vote| vote["balances"] }.reduce({}, :merge)
      { "status" => "read", "balances" => balances, "sum" => balances.values.sum }
    end

    # Phase two, one shard after the other. Whoever doesn't answer is told again later.
    def finish(tx, commit, shards, failpoints: true)
      left = shards.each_with_index.reject do |shard, i|
        @failpoint.("mid_commit") if failpoints && commit && i == 1
        ask(shard, { "api" => commit ? "commit" : "abort", "tx" => tx })
      end.map(&:first)
      @lock.synchronize do
        @running.delete(tx)
        if left.any? then @pending << [ tx, commit, left ]
        elsif commit then write("t" => "done", "tx" => tx)
        end
      end
    end

    def run_saga(saga)
      id, from, to, amount = saga.values_at("id", "from", "to", "amount")
      debit = step(id, "debit", from, -amount)
      return end_saga(id, "failed", debit["reason"]) unless debit["ok"]

      @failpoint.("saga_after_debit")
      credit = step(id, "credit", to, amount)
      return end_saga(id, "done") if credit["ok"]

      step(id, "refund", from, amount, compensation: true)
      end_saga(id, "compensated", credit["reason"])
    end

    # Until there is an answer: a step may have happened, and only asking again tells.
    def step(id, name, account, amount, compensation: false)
      @lock.synchronize { @sagas[id]["step"] = name }
      request = { "api" => "step", "id" => "#{id}:#{name}", "account" => account, "amount" => amount, "compensation" => compensation }
      loop do
        answer = begin
          @call.(Transactions.shard_of(account, @shards), request)
        rescue Unreachable
          nil
        rescue Refused => e
          raise unless e.code == "busy" # held by a two-phase transaction

          nil
        end
        return answer if answer

        @pause.()
      end
    end

    # Not synced: lost, the saga runs again, and every step answers as before.
    def end_saga(id, status, reason = nil)
      @lock.synchronize do
        write({ "t" => "saga_end", "id" => id, "status" => status, "reason" => reason }.compact)
        @outcomes[id]
      end
    end

    def write(record)
      @journal.append(record).tap { apply(record) }
    end

    def apply(record)
      case record["t"]
      when "commit"
        @committed[record["tx"]] = record["shards"]
        outcome(record["id"], "2pc", "status" => "committed")
      when "abort" then outcome(record["id"], "2pc", "status" => "aborted", "reason" => record["reason"])
      when "done" then @done << record["tx"]
      when "saga" then @sagas[record["id"]] = record
      when "saga_end"
        @sagas.delete(record["id"])
        outcome(record["id"], "saga", record.slice("status", "reason"))
      end
    end

    def outcome(id, mode, result)
      @outcomes[id] = result
      @recent << result.merge("id" => id, "mode" => mode)
      @recent.shift if @recent.size > 100
    end

    def ask(shard, request)
      @call.(shard, request)
    rescue Unreachable
      nil
    end

    def parallel(groups, &) = groups.map { |shard, list| Thread.new { yield shard, list } }.map(&:value)

    def check(request)
      id, mode, from, to, amount = request.values_at("id", "mode", "from", "to", "amount")
      valid = id.is_a?(String) && id.match?(/\A[\w-]{1,60}\z/) && !id.start_with?("audit-") && MODES.include?(mode) &&
              ACCOUNTS.include?(from) && ACCOUNTS.include?(to) && from != to && amount.is_a?(Integer) && amount.between?(1, 1_000_000)
      raise Refused.new("invalid", "a transfer is id, mode (2pc or saga), from, to (two accounts A00 to A29) and amount (1 to 1000000)") unless valid

      [ id, mode, from, to, amount ]
    end
  end
end
