# The last few thousand answers. Nearly everybody types the same few beginnings.
# A hash remembers the order of insertion: the first is the one not used longest.
class LruCache
  def initialize(limit)
    @limit = limit
    @entries = {}
    @lock = Mutex.new
  end

  def [](key)
    @lock.synchronize do
      next unless @entries.key?(key)

      @entries[key] = @entries.delete(key)
    end
  end

  def []=(key, value)
    @lock.synchronize do
      @entries.delete(key)
      @entries[key] = value
      @entries.shift if @entries.size > @limit
    end
  end

  def size = @lock.synchronize { @entries.size }
end
