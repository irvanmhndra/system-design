module Exchange
  # The open orders of one share: buyers on one side, sellers on the other. The best
  # price comes first, and at the same price whoever came first.
  #
  # What happens most is: add at the end of a price, take from the front of the
  # best one, and cancel somewhere in the middle. All three without searching:
  # the prices are a sorted array with the best at its end, and each price has a
  # Hash, which keeps the order of insertion and deletes in one step.
  class Book
    Level = Struct.new(:price, :quantity, :orders)

    class Side
      def initialize(sign)
        @sign = sign # buyers want high prices, sellers low ones: turned round, both want the highest
        @levels = {}
        @prices = []
      end

      def best = @levels[@prices.last]
      def empty? = @prices.empty?
      def each = @prices.reverse_each { |price| yield @levels[price] }

      # Is this level at least as good as that price? nil takes any.
      def reaches?(level, price) = price.nil? || level.price * @sign >= price * @sign

      def add(order)
        key = order.price * @sign
        level = @levels[key] ||= begin
          @prices.insert(@prices.bsearch_index { |other| other > key } || @prices.size, key)
          Level.new(order.price, 0, {})
        end
        level.orders[order.id] = order
        level.quantity += order.left
      end

      def reduce(order, quantity) = @levels[order.price * @sign].quantity -= quantity

      def remove(order)
        key = order.price * @sign
        level = @levels[key]
        level.orders.delete(order.id)
        level.quantity -= order.left
        return unless level.orders.empty?

        @levels.delete(key)
        @prices.delete_at(@prices.bsearch_index { |other| other >= key })
      end

      def top(count) = @prices.last(count).reverse.map { |key| @levels[key].then { |level| [ level.price, level.quantity, level.orders.size ] } }
    end

    attr_reader :buy, :sell

    def initialize
      @buy = Side.new(1)
      @sell = Side.new(-1)
    end

    def side(name) = name == "buy" ? @buy : @sell
    def against(name) = name == "buy" ? @sell : @buy
  end
end
