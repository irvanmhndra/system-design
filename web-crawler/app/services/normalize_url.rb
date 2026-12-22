# One page, one spelling. "HTTP://Example.com:80/a/../b?utm_source=x#top" and
# "http://example.com/b" are the same page, and must be fetched once.
module NormalizeUrl
  MAX_LENGTH = 1000
  # Say where the visitor came from or who they are, never what the page is.
  NOISE = /\A(utm_\w+|gclid|fbclid|ref|phpsessid|sessionid|sid)\z/i

  # Returns the URL, or nil if it's nothing we can fetch.
  def self.call(href, base: nil)
    href = href.to_s.strip.gsub(/[^\x21-\x7e]/) { |char| URI.encode_uri_component(char) }
    uri = base ? URI.join(base, href) : URI.parse(href)
    return unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?

    uri = uri.normalize # lower-case scheme and host, "/" for an empty path
    uri.port = uri.default_port if uri.port.nil?
    uri.host = uri.host.delete_suffix(".")
    uri.path = clean_path(uri.path)
    uri.query = clean_query(uri.query)
    uri.fragment = nil
    uri.to_s.then { |url| url if url.length <= MAX_LENGTH }
  rescue URI::Error, ArgumentError
    nil
  end

  def self.origin(url) = URI.parse(url).origin

  def self.clean_path(path)
    # Join resolves "..", but only for relative links.
    parts = path.split("/", -1).drop(1).each_with_object([]) do |part, kept|
      case part
      when "." then next
      when ".." then kept.pop
      else kept << part
      end
    end
    # %7E and ~ are the same, %2f and %2F too.
    "/" + parts.join("/").gsub(/%\h\h/) { |code| (char = code[1, 2].hex.chr).match?(/[A-Za-z0-9\-._~]/) ? char : code.upcase }
  end
  private_class_method :clean_path

  def self.clean_query(query)
    kept = query.to_s.split("&").reject { |pair| pair.empty? || pair.split("=", 2).first.to_s.match?(NOISE) }
    kept.sort.join("&").presence
  end
  private_class_method :clean_query
end
