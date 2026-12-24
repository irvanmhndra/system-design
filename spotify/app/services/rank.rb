# Copied from the Jira app (jira/app/services/rank.rb), where it orders a board.
# Here it orders a playlist: moving a track writes one row, and two people
# adding at the same place both keep their tracks.
#
# Board order without renumbering (the idea behind Jira's LexoRank).
#
# Storing position 1, 2, 3 means moving one card rewrites every card below it.
# Instead each issue has a string rank, and the list is sorted by it. Moving a
# card writes ONE row: its new rank is a string that sorts between its two new
# neighbours. There is always room, because strings can get longer:
#
#   between("00010000", "00020000") => "0001i"
#   between("0001i", "00020000")    => "0001r"
#
# Ranks only grow when the same gap is split again and again. Past MAX_LENGTH,
# Playlists#respace! spaces them out again.
module Rank
  DIGITS = "0123456789abcdefghijklmnopqrstuvwxyz".freeze
  BASE = DIGITS.length
  WIDTH = 8 # new ranks are 8 digits, so byte order equals numeric order
  STEP = BASE**4 # the gap left between appended issues: room for ~1.7M appends
  LIMIT = BASE**WIDTH
  MAX_LENGTH = 32

  module_function

  # The rank at position `index` of an evenly spaced list.
  def spaced(index) = encode((index + 1) * STEP)

  # A rank after `last`. Used for appends, which are by far the most common
  # case. Midpoints would add a digit every few appends; a fixed step stays short.
  def after(last)
    return spaced(0) if last.nil?

    next_value = last[0, WIDTH].ljust(WIDTH, "0").to_i(BASE) + STEP
    next_value < LIMIT ? encode(next_value) : between(last, nil)
  end

  # A rank strictly between two others. nil means "no neighbour on this side".
  # Works digit by digit, like finding a decimal between 0.12 and 0.13 (0.125).
  def between(low, high)
    low = low.to_s
    raise ArgumentError, "#{low.inspect} must sort before #{high.inspect}" if high && low >= high

    prefix = +""
    bounded = !high.nil? # false once we are already certain to stay below `high`
    position = 0

    loop do
      low_digit = digit(low, position) || 0
      high_digit = bounded ? digit(high, position) : BASE
      raise ArgumentError, "no rank fits between #{low.inspect} and #{high.inspect}" if high_digit.nil?

      if high_digit - low_digit > 1
        # The midpoint is above low_digit, so the result never ends in "0" and
        # there is always room to go below it later.
        return prefix << DIGITS[(low_digit + high_digit) / 2]
      end

      prefix << DIGITS[low_digit]
      bounded = false if high_digit - low_digit == 1
      position += 1
    end
  end

  def too_long?(rank) = rank.length > MAX_LENGTH

  def encode(value) = value.to_s(BASE).rjust(WIDTH, "0")
  private_class_method :encode

  def digit(rank, position)
    char = rank[position] or return nil
    DIGITS.index(char)
  end
  private_class_method :digit
end
