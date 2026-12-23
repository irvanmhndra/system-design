module Transactions
  # Checks the books after the fact: what each shard really moved, against what the
  # clients asked for and were told.
  module Books
    module_function

    # transfers: id => {mode:, from:, to:, amount:, said:} where said is the status the
    # client got, or "unknown". ledger: [reference, account, amount] from every shard.
    def problems(transfers, ledger, balances)
      problems = []
      groups = ledger.group_by { |reference, _, _| reference.split(/[~:]/).first }
      (groups.keys - transfers.keys).each { |id| problems << "money moved for #{id}, which nobody asked for" }
      transfers.each do |id, transfer|
        entries = groups.fetch(id, [])
        from, to, amount, said = transfer.values_at(:from, :to, :amount, :said)
        if transfer[:mode] == "2pc"
          problems << "#{id} happened #{entries.map(&:first).uniq.size} times" if entries.map(&:first).uniq.size > 1
          whole = entries.map { |_, account, moved| [ account, moved ] }.sort == [ [ from, -amount ], [ to, amount ] ].sort
          happened = !entries.empty?
          problems << "#{id} happened only in part: #{entries}" if happened && !whole
          problems << "#{id} was #{said}, but #{happened ? 'it happened' : 'nothing moved'}" if (said == "committed" && !happened) || (said == "aborted" && happened)
        else
          steps = entries.map { |reference, account, moved| [ reference.split(":").last, account, moved ] }.sort
          shapes = { "failed" => [], "done" => [ [ "credit", to, amount ], [ "debit", from, -amount ] ], "compensated" => [ [ "debit", from, -amount ], [ "refund", from, amount ] ] }
          shape = shapes.key(steps)
          problems << "saga #{id} stopped half way: #{steps}" unless shape
          problems << "saga #{id} was #{said}, but it is #{shape}" if shape && said != "unknown" && said != shape
        end
      end
      expected = Hash.new(START)
      ledger.each { |_, account, moved| expected[account] += moved }
      balances.each { |account, balance| problems << "#{account} has #{balance}, its ledger says #{expected[account]}" unless balance == expected[account] }
      problems << "#{balances.values.sum} in all instead of #{TOTAL}" unless balances.values.sum == TOTAL
      balances.each { |account, balance| problems << "#{account} is at #{balance}" if balance.negative? }
      problems
    end
  end
end
