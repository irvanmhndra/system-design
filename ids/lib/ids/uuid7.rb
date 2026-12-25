module Ids
  # 128 bits and no coordination at all: 48 bits of milliseconds, then 74 random
  # ones. Sorts by time like a snowflake, and nobody has to hand out worker numbers.
  module Uuid7
    module_function

    def generate(time = Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond))
      random = SecureRandom.random_number(2**74)
      bits = time << 80 | 7 << 76 | (random >> 62) << 64 | 0b10 << 62 | random & (2**62 - 1)
      ("%032x" % bits).unpack("a8a4a4a4a12").join("-")
    end
  end
end
