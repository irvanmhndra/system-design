module Leaderboard
  # One number that sorts the way the rules say: more points first, and with equal
  # points whoever had them first. Redis keeps scores as doubles, which are exact up
  # to 2^53:
  #
  #   22 bits: points | 31 bits: seconds that are left until 2094
  #
  # Without the second part, Redis sorts equal scores by the name of the player.
  module Value
    EPOCH = Time.utc(2026).to_i
    LATE = 2**31 - 1
    MOST = 2**22 - 1 # 4,194,303 points

    module_function

    def pack(points, reached_at) = points << 31 | LATE - (reached_at.to_i - EPOCH)
    def points(value) = value.to_i >> 31
    def reached_at(value) = Time.at(EPOCH + LATE - (value.to_i & LATE)).utc
  end
end
