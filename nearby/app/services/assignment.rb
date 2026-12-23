# Who goes to whom. Giving everybody the driver nearest to them sounds right and
# isn't: the first rider takes the driver that the second one needed most.
#
#   A is 100 m from Ann and 200 m from Bob. B is 300 m from Ann and 2000 m from Bob.
#   One after the other: Ann gets A (100), Bob gets B (2000). Together 2100.
#   Both at once:        Ann gets B (300), Bob gets A (200).  Together 500.
module Assignment
  # The exact way takes n³ steps: 0.1 s for 100 riders, 0.7 s for 200, and there is
  # one second. A group bigger than this is served nearest pair first.
  EXACT = 100

  module_function

  # costs: { rider => { driver => meters } }, only the pairs that are possible.
  # Returns { rider => driver }: as many as possible, and of those the cheapest.
  def solve(costs)
    groups(costs).reduce({}) { |result, group| result.merge(group.size > EXACT ? greedy(group) : exact(group)) }
  end

  # Riders who share no driver, not even through others, don't concern each other.
  def groups(costs)
    parent = {}
    find = lambda do |x|
      root = x
      root = parent[root] while parent.fetch(root, root) != root
      parent[x], x = root, parent[x] while parent.fetch(x, root) != root
      root
    end
    costs.each { |rider, drivers| drivers.each_key { |driver| parent[find.([ :rider, rider ])] = find.([ :driver, driver ]) } }
    costs.reject { |_, drivers| drivers.empty? }.group_by { |rider, _| find.([ :rider, rider ]) }.values.map(&:to_h)
  end

  def greedy(costs)
    result, taken = {}, Set.new
    costs.flat_map { |rider, drivers| drivers.map { |driver, meters| [ meters, rider, driver ] } }.sort_by(&:first).each do |_, rider, driver|
      result[rider] = driver if !result.key?(rider) && taken.add?(driver)
    end
    result
  end

  # The Hungarian algorithm: riders come one by one, and each may push others to
  # their second choice when that is cheaper for all. "Nobody" is a choice, too,
  # and so expensive that it is only taken when there is no other.
  def exact(costs)
    riders = costs.keys
    drivers = costs.values.flat_map(&:keys).uniq
    nobody = (costs.values.flat_map(&:values).max + 1) * (riders.size + 1)
    never = nobody * (riders.size + 1)
    width = drivers.size + riders.size
    matrix = riders.map { |rider| Array.new(width) { |j| j < drivers.size ? costs[rider][drivers[j]] || never : nobody } }

    row_price, column_price = Array.new(riders.size + 1, 0.0), Array.new(width + 1, 0.0)
    owner, way = Array.new(width + 1, 0), Array.new(width + 1, 0) # 1-based; column 0 is the start
    (1..riders.size).each do |rider|
      owner[0] = rider
      column = 0
      least, used = Array.new(width + 1, Float::INFINITY), Array.new(width + 1, false)
      loop do
        used[column] = true
        row, delta, following = owner[column], Float::INFINITY, 0
        (1..width).each do |j|
          next if used[j]

          cost = matrix[row - 1][j - 1] - row_price[row] - column_price[j]
          least[j], way[j] = cost, column if cost < least[j]
          delta, following = least[j], j if least[j] < delta
        end
        (0..width).each do |j|
          if used[j]
            row_price[owner[j]] += delta
            column_price[j] -= delta
          else
            least[j] -= delta
          end
        end
        column = following
        break if owner[column].zero?
      end
      until column.zero?
        owner[column] = owner[way[column]]
        column = way[column]
      end
    end
    (1..drivers.size).filter_map { |j| [ riders[owner[j] - 1], drivers[j - 1] ] if owner[j].positive? && matrix[owner[j] - 1][j - 1] < nobody }.to_h
  end
end
