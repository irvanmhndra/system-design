# Operational transformation: how two people can type at the same time.
#
# An operation walks through the whole text from start to end:
#    5     keep 5 characters
#   "hi"   insert "hi" here
#   -3     delete 3 characters
#
# "hello" with [5, " you"] becomes "hello you". Positions count Unicode code
# points. JavaScript strings count UTF-16 units, where an emoji is 2, so
# public/ot.js splits them first. Get that wrong and an emoji breaks the document.
module Ot
  class Invalid < StandardError; end

  # Also puts it in its shortest form: [1, 2, "a", "b"] -> [3, "ab"].
  def self.build(ops)
    ops.each_with_object([]) do |op, result|
      next if op == 0 || op == ""

      last = result.last
      if (op.is_a?(String) && last.is_a?(String)) || (op.is_a?(Integer) && last.is_a?(Integer) && op.positive? == last.positive?)
        result[-1] = last + op
      else
        result << op
      end
    end
  end

  # From outside, so anything can be in there.
  def self.check!(ops)
    valid = ops.is_a?(Array) && ops.size <= 10_000 && ops.all? { |op| op.is_a?(Integer) || (op.is_a?(String) && op.valid_encoding? && op.exclude?("\u0000")) }
    raise Invalid, "ops must be a list of numbers and strings" unless valid
  end

  # How long the text must be for this operation to fit.
  def self.base_length(ops) = ops.sum { |op| op.is_a?(Integer) ? op.abs : 0 }

  def self.apply(text, ops)
    raise Invalid, "the operation is for #{base_length(ops)} characters, the text has #{text.length}" if base_length(ops) != text.length

    position = 0
    ops.each_with_object(+"") do |op, result|
      next result << op if op.is_a?(String)

      result << text[position, op] if op.positive?
      position += op.abs
    end
  end

  # The heart of it. `first` and `second` were made at the same time, on the
  # same text. Returns both, changed so that each can go AFTER the other:
  #
  #   text + first + second'  ==  text + second + first'
  #
  # Both insert at the same place? `first` comes first. Server and browsers
  # must agree on that, or they'd end up with different texts.
  def self.transform(first, second)
    a, b = first.dup, second.dup
    new_first, new_second = [], []

    until a.empty? && b.empty?
      if a.first.is_a?(String)
        new_first << a.first
        new_second << a.shift.length # step over what the other one inserted
        next
      elsif b.first.is_a?(String)
        new_first << b.first.length
        new_second << b.shift
        next
      end
      raise Invalid, "the operations are for different texts" if a.empty? || b.empty?

      # Both are numbers now: handle the part they have in common.
      size = [ a.first.abs, b.first.abs ].min
      keep_a, keep_b = a.first.positive?, b.first.positive?
      if keep_a && keep_b
        new_first << size
        new_second << size
      elsif keep_b # first deletes, second keeps
        new_first << -size
      elsif keep_a
        new_second << -size
      end # both delete the same: already gone, nothing left to do
      [ a, b ].each { |list| use_up(list, size) }
    end
    [ build(new_first), build(new_second) ]
  end

  # The smallest change that turns one text into another: skip what's the same
  # at the start and at the end.
  def self.diff(from, to)
    a, b = from.chars, to.chars
    shorter = [ a.size, b.size ].min
    start = 0
    start += 1 while start < shorter && a[start] == b[start]
    tail = 0
    tail += 1 while tail < shorter - start && a[-1 - tail] == b[-1 - tail]
    build([ start, -(a.size - start - tail), b[start, b.size - start - tail].join, tail ])
  end

  def self.use_up(list, size)
    left = list.first.abs - size
    left.zero? ? list.shift : list[0] = (list.first.positive? ? left : -left)
  end
  private_class_method :use_up
end
