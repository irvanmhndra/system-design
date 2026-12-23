# A hash with a fixed number of entries that many threads can use. The oldest go
# first: an attacker with a million addresses must not fill our memory.
class Memory
  def initialize(size)
    @size = size
    @entries = {}
    @lock = Mutex.new
  end

  def [](key) = @lock.synchronize { @entries[key] }

  # Replaces the entry with what the block makes of it, in one step. nil removes it.
  def update(key)
    @lock.synchronize do
      value = yield(@entries.delete(key))
      @entries[key] = value unless value.nil?
      @entries.shift if @entries.size > @size
      value
    end
  end

  def size = @lock.synchronize { @entries.size }
end
