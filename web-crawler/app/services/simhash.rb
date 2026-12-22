# A normal hash changes completely when one word does. This one barely changes,
# so nearly equal texts get nearly equal hashes: count the differing bits.
#
# Every 3 words in a row are hashed to 64 bits. Each bit of the result is a
# vote: mostly ones there -> 1, mostly zeros -> 0. A few changed words change
# a few votes, and most outcomes stay the same.
module Simhash
  CLOSE = 3        # differing bits, out of 64
  MIN_WORDS = 50   # shorter texts are close to each other by accident
  MAX_WORDS = 5000

  def self.of(text)
    words = text.downcase.scan(/[[:alnum:]]+/).first(MAX_WORDS)
    return if words.size < MIN_WORDS

    votes = Array.new(64, 0)
    # Each one counts once. Otherwise a menu repeating the same words outvotes
    # the article, and every page of a site looks like a copy of the first.
    words.each_cons(3).uniq.each do |three|
      hash = Digest::MD5.digest(three.join(" ")).unpack1("Q")
      64.times { |bit| votes[bit] += hash[bit] == 1 ? 1 : -1 }
    end
    votes.each_with_index.sum { |vote, bit| vote.positive? ? 1 << bit : 0 }
  end

  # How to find "at most 3 bits different" without comparing to every page? Cut
  # the 64 bits into 4 pieces. 3 differences can't touch all 4, so at least one
  # piece is exactly the same, and "the same" is what an index is good at.
  def self.bands(hash) = Array.new(4) { |i| (i << 16) | ((hash >> (i * 16)) & 0xffff) }
  def self.distance(a, b) = (a ^ b).digits(2).sum

  # Postgres has signed 64-bit numbers only.
  def self.to_signed(hash) = [ hash ].pack("Q").unpack1("q")
  def self.to_unsigned(hash) = [ hash ].pack("q").unpack1("Q")

  # The id of an original page this text nearly equals, or nil.
  def self.near(hash, except:)
    Page.where(duplicate_of_id: nil).where.not(url_id: except).where("bands && ARRAY[?]::integer[]", bands(hash))
        .order(:url_id).limit(1000).pluck(:url_id, :simhash)
        .find { |_, other| distance(hash, to_unsigned(other)) <= CLOSE }&.first
  end
end
