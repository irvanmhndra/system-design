# A finished set of phrases as one string of bytes: written once, never changed,
# read without decoding it first.
#
# A search must not walk everything below "n" to find the ten best phrases, so
# each node already carries the best ones below it. A lookup costs the length of
# the prefix, whether there are a thousand phrases or ten million.
#
#   (root) top: new york, news, netflix
#     └─ "ne" top: new york, news, netflix
#          ├─ "tflix"                      a chain without a branch is one edge,
#          └─ "w" top: new york, news      so there are at most 2 nodes a phrase
#               ├─ " york"
#               └─ "s"
#
# Why bytes, and not Ruby objects: a million small objects take hundreds of MB,
# and the garbage collector walks them all, again and again, while people wait.
# This is one object.
#
#   header  "TRIE1\0\0\0"  top-k  phrases  offset of the index  offset of the root
#   phrases score (double), length (u16), text
#   index   offset of each phrase (u32); phrases are in byte order
#   nodes   count (u8), phrase ids (u32 each), children (u16), and for each child:
#           first byte (u8), length of the edge (u16), offset of its text (u32, it
#           points into a phrase), offset of the node (u32)
class Trie
  class Corrupt < StandardError; end

  MAGIC = "TRIE1\0\0\0".b.freeze
  HEADER = 24
  CHILD = 11

  # entries: [[text, score], ...]. Returns the bytes.
  def self.build(entries, top:) = Builder.new(entries, top).build

  class Builder
    def initialize(entries, top)
      @entries = entries.map { |text, score| [ text.b, score ] }.sort_by!(&:first)
      @top = top
      raise ArgumentError, "a phrase is there twice" if @entries.each_cons(2).any? { |a, b| a[0] == b[0] }
    end

    def build
      @out = "\0".b * HEADER
      @texts = @entries.map do |text, score|
        at = @out.bytesize
        @out << [ score, text.bytesize ].pack("ES<") << text
        at + 10
      end
      index = @out.bytesize
      @out << @texts.map { |at| at - 10 }.pack("L<*")
      root, = node(0, @entries.size, 0)
      raise ArgumentError, "more than 4 GB: use more shards" if @out.bytesize >= 2**32

      @out[0, HEADER] = MAGIC + [ @top, @entries.size, index, root ].pack("L<4")
      @out
    end

    private

    # The entries from low up to high share their first `depth` bytes. Children are
    # written before their parent, which needs their offsets and their best phrases.
    def node(low, high, depth)
      best = []
      children = []
      if low < high && @entries[low][0].bytesize == depth # a phrase ends here
        best << low
        low += 1
      end
      while low < high
        byte = @entries[low][0].getbyte(depth)
        stop = (low...high).bsearch { |i| @entries[i][0].getbyte(depth) > byte } || high
        shared = shared_length(@entries[low][0], @entries[stop - 1][0], depth)
        offset, child_best = node(low, stop, shared)
        children << [ byte, shared - depth, @texts[low] + depth, offset ].pack("CS<L<L<")
        best.concat(child_best)
        low = stop
      end
      # Equal scores: the first in byte order, so that every build and every shard agrees.
      best = best.sort_by { |id| [ -@entries[id][1], id ] }.first(@top)
      at = @out.bytesize
      @out << [ best.size, *best ].pack("CL<*") << [ children.size ].pack("S<") << children.join
      [ at, best ]
    end

    # In sorted order, what the first and the last share, all in between share too.
    def shared_length(first, last, from)
      limit = [ first.bytesize, last.bytesize ].min
      from += 1 while from < limit && first.getbyte(from) == last.getbyte(from)
      from
    end
  end

  def self.load(path, sha256:)
    data = File.binread(path)
    raise Corrupt, "#{path}: the checksum is wrong" unless Digest::SHA256.hexdigest(data) == sha256

    new(data)
  end

  attr_reader :size

  def initialize(data)
    raise Corrupt, "not a trie" unless data.byteslice(0, 8) == MAGIC

    @data = data.freeze
    _, @size, @index, @root = data.unpack("L<4", offset: 8)
  end

  def bytesize = @data.bytesize

  # The best phrases that start with prefix: [[text, score], ...], best first.
  def top(prefix, limit)
    node = find(prefix.b) or return []
    count = @data.getbyte(node)
    @data.unpack("L<#{[ count, limit ].min}", offset: node + 1).map { |id| phrase(id) }
  end

  private

  # The node where the prefix ends, or the end of the edge it ends in: every
  # phrase below is the same.
  def find(prefix)
    node = @root
    at = 0
    while at < prefix.bytesize
      length, text, node = child(node, prefix.getbyte(at))
      return nil unless node

      compare = [ length, prefix.bytesize - at ].min
      return nil unless @data.byteslice(text, compare) == prefix.byteslice(at, compare)

      at += compare
    end
    node
  end

  def child(node, byte)
    at = node + 1 + @data.getbyte(node) * 4
    low = 0
    high = @data.unpack1("S<", offset: at)
    at += 2
    while low < high
      middle = (low + high) / 2
      entry = at + middle * CHILD
      found = @data.getbyte(entry)
      return @data.unpack("S<L<L<", offset: entry + 1) if found == byte

      found < byte ? low = middle + 1 : high = middle
    end
    nil
  end

  def phrase(id)
    at = @data.unpack1("L<", offset: @index + id * 4)
    score, length = @data.unpack("ES<", offset: at)
    [ @data.byteslice(at + 10, length).force_encoding(Encoding::UTF_8), score ]
  end
end
