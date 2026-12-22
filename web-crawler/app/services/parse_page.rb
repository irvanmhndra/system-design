module ParsePage
  MAX_TEXT = 100_000 # characters
  MAX_LINKS = 500

  Result = Data.define(:title, :text, :links, :index?)

  def self.call(html, url)
    document = Nokogiri::HTML5.parse(html, max_errors: 0, max_tree_depth: 1000)
    rules = document.css("meta[name=robots]").pluck("content").join(",").downcase
    base = NormalizeUrl.call(document.at_css("base[href]")&.[]("href"), base: url) || url
    links = rules.include?("nofollow") ? [] : document.css("a[href]").reject { |a| a["rel"].to_s.include?("nofollow") }.pluck("href")
    document.css("script, style, noscript, template").remove

    Result.new(title: clean(document.at_css("title")&.text).truncate(300), text: clean(document.at_css("body")&.text)[0, MAX_TEXT],
               links: links.first(MAX_LINKS).filter_map { |href| NormalizeUrl.call(href, base:) }.uniq - [ url ],
               index?: rules.exclude?("noindex"))
  rescue ArgumentError # deeper than max_tree_depth
    Result.new(title: "", text: "", links: [], index?: false)
  end

  # Postgres can't store a zero byte.
  def self.clean(text) = text.to_s.scrub("").delete("\u0000").squish
  private_class_method :clean
end
