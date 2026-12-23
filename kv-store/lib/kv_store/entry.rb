module KvStore
  # How one key and its value look on disk, in the log and in the tables:
  #
  #   key length (4 bytes) | value length (4 bytes) | key | value
  #
  # A nil value means "removed from this node".
  module Entry
    HEADER = 8
    REMOVED = 0xFFFFFFFF

    def self.dump(key, value)
      [ key.bytesize, value ? value.bytesize : REMOVED ].pack("NN") + key.b + (value ? value.b : "".b)
    end

    # Returns [key, value, position after it], or nil if the bytes run out.
    def self.load(bytes, at = 0)
      return if at + HEADER > bytes.bytesize

      key_size, value_size = bytes.byteslice(at, HEADER).unpack("NN")
      removed = value_size == REMOVED
      value_size = 0 if removed
      finish = at + HEADER + key_size + value_size
      return if finish > bytes.bytesize

      key = bytes.byteslice(at + HEADER, key_size)
      [ key, removed ? nil : bytes.byteslice(at + HEADER + key_size, value_size), finish ]
    end

    def self.each(bytes)
      return enum_for(:each, bytes) unless block_given?

      at = 0
      while (key, value, at = load(bytes, at))
        yield key, value
      end
    end
  end
end
