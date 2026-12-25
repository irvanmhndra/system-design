module Ids
  # What the 64 bits mean:
  #
  #   0 | 41 bits: milliseconds since 2026 | 10 bits: worker | 12 bits: sequence
  #
  # The first bit stays 0, because most languages and databases only have signed
  # numbers. Time comes first, so sorting by id is sorting by time.
  module Layout
    EPOCH = 1_767_225_600_000 # 2026-01-01T00:00:00Z. 41 bits last until 2095
    WORKERS = 2**10
    SEQUENCES = 2**12
    LAST_TIME = EPOCH + 2**41 - 1

    module_function

    def pack(time, worker, sequence) = (time - EPOCH) << 22 | worker << 12 | sequence

    def unpack(id)
      { time: (id >> 22) + EPOCH, worker: id >> 12 & (WORKERS - 1), sequence: id & (SEQUENCES - 1) }
    end

    # The smallest id of a moment: "everything since yesterday" becomes a range of
    # the primary key, without an index on created_at.
    def first_at(time) = pack(time, 0, 0)
  end
end
