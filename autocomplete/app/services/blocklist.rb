# Words that are never suggested. They work twice: every answer is filtered, so a
# new word is gone from the API within a second (browsers and a CDN may keep an
# answer for up to 90 seconds, or have to be purged), and the next build leaves its phrases out,
# so the filter has little to do.
class Blocklist
  def self.current = new(BlockedTerm.pluck(:term))

  def initialize(terms)
    # Whole words: "ass" must not hide "assignment help".
    @pattern = /(?<![[:alnum:]])(?:#{Regexp.union(terms).source})(?![[:alnum:]])/ if terms.any?
  end

  def blocked?(phrase) = @pattern ? @pattern.match?(phrase) : false
end
