# Reads robots.txt (RFC 9309): what a site asks crawlers to leave alone.
class Robots
  MAX_DELAY = 60

  attr_reader :delay

  def initialize(text)
    groups = parse(text.to_s)
    name = Http::AGENT.split("/").first.downcase
    # A group for us by name replaces the one for everybody.
    group = groups.select { |agents, _| agents.include?(name) }.presence || groups.select { |agents, _| agents.include?("*") }
    @rules = group.flat_map(&:last)
    @delay = @rules.filter_map { |field, value| Float(value, exception: false) if field == "crawl-delay" }.max&.clamp(0, MAX_DELAY)
  end

  # The longest matching rule wins; on a tie, allow.
  def allow?(url)
    path = URI.parse(url).request_uri
    best = @rules.select { |field, value| %w[allow disallow].include?(field) && value != "" && matches?(value, path) }
                 .max_by { |field, value| [ value.length, field == "allow" ? 1 : 0 ] }
    best.nil? || best.first == "allow"
  end

  private

  # => [[["googlebot", "*"], [["disallow", "/admin"], ...]], ...]
  def parse(text)
    groups = []
    text.scrub.each_line do |line|
      field, value = line.sub(/#.*/, "").split(":", 2).map(&:strip)
      next if value.nil?

      field = field.downcase
      if field == "user-agent"
        groups << [ [], [] ] if groups.empty? || groups.last.last.any?
        groups.last.first << value.downcase
      elsif groups.any?
        groups.last.last << [ field, value ]
      end
    end
    groups
  end

  # "*" is anything, "$" at the end is the end. File.fnmatch would backtrack
  # forever on "/a*a*a*a*a*b", so find the pieces from left to right instead.
  def matches?(rule, path)
    anchored = rule.end_with?("$")
    pieces = rule.delete_suffix("$").split("*", -1)
    return false unless path.start_with?(pieces.first)

    position = pieces.first.length
    return !anchored || position == path.length if pieces.one?

    last = pieces.pop if anchored
    pieces.drop(1).each do |piece|
      found = path.index(piece, position) or return false
      position = found + piece.length
    end
    !anchored || (path.length - last.length >= position && path.end_with?(last))
  end
end
