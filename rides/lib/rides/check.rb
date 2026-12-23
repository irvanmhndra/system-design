module Rides
  # After a run: does what the drivers did, what the workflows say and what the wallet
  # took add up?
  module Check
    module_function

    # flows: the engine's summaries; rides: [driver, trip, started, ended] as the
    # phones saw them; charges: the wallet's.
    def problems(flows, rides, charges)
      problems = []
      by_id = flows.to_h { |flow| [ flow["id"], flow ] }
      problems << "#{flows.count { |flow| !flow['closed'] }} workflows never ended" if flows.any? { |flow| !flow["closed"] }

      rides.group_by(&:first).each do |driver, list|
        list.sort_by { |ride| ride[2] }.each_cons(2) do |a, b|
          problems << "#{driver} was on #{a[1]} and #{b[1]} at once" if b[2] < a[3]
        end
      end
      rides.group_by { |ride| ride[1] }.each do |trip, list|
        problems << "#{trip} was driven #{list.size} times" if list.size > 1
        flow = by_id[trip]
        problems << "#{list.first[0]} drove #{trip}, which no workflow knows" unless flow
        next unless flow&.dig("result", "driver")

        problems << "#{trip} was driven by #{list.first[0]}, but its workflow says #{flow['result']['driver']}" if flow["result"]["driver"] != list.first[0]
      end

      charged = charges.group_by { |charge| charge["key"] }
      flows.each do |flow|
        result = flow["result"] || {}
        if result["status"] == "completed"
          problems << "#{flow['id']} was completed, but nobody drove it" unless rides.any? { |ride| ride[1] == flow["id"] }
          list = charged.fetch(flow["id"], [])
          problems << "#{flow['id']} was charged #{list.size} times" if list.size != 1
          problems << "#{flow['id']} was charged #{list.first['amount']} instead of #{result['fare']}" if list.size == 1 && list.first["amount"] != result["fare"]
        elsif charged.key?(flow["id"])
          problems << "#{flow['id']} ended #{result['status'].inspect}, but was charged"
        end
      end
      charged.each_key { |key| problems << "#{key} was charged, but no workflow knows it" unless by_id.key?(key) }
      problems
    end
  end
end
