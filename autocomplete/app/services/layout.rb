# Which shard holds which phrases. Shards are ranges of the sorted phrases, and
# the borders are chosen from the phrases themselves: with "one shard a letter",
# "s" would be swamped and "x" would sleep.
#
# A prefix can reach over a border ("s" when the border is "sm"). Then every
# shard it touches is asked, and the answers are merged. That is exact: a phrase
# that belongs to the best k overall is among the best k of its own shard.
class Layout
  # Splits sorted entries [[text, score], ...] into `shards` runs. Half the weight
  # of a phrase is its score (how often it's looked up), half is that it exists
  # (the memory it takes).
  def self.split(entries, shards)
    total = entries.sum { |_, score| score }
    total = 1.0 unless total.positive?
    parts = Array.new(shards) { [] }
    weight = 0.0
    entries.each do |entry|
      own = (entry[1] / total + 1.0 / entries.size) / 2
      parts[[ ((weight + own / 2) * shards).floor, shards - 1 ].min] << entry # by its middle
      weight += own
    end
    parts
  end

  # starts: the first phrase of each shard, nil for a shard without phrases.
  def initialize(starts)
    @starts = starts.map { |start| start&.b }
    @filled = @starts.each_index.select { |i| @starts[i] }
  end

  def for(prefix)
    prefix = prefix.b
    @filled.each_with_index.filter_map do |shard, i|
      following = @filled[i + 1] && @starts[@filled[i + 1]]
      begins_before_the_end = @starts[shard] <= prefix || @starts[shard].start_with?(prefix)
      shard if begins_before_the_end && (following.nil? || following > prefix)
    end
  end
end
