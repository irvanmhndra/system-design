# Three small websites with everything that makes crawling hard. Development
# only: http://news.localhost:8108, http://shop.localhost:8108 and
# http://mirror.localhost:8108.
class FakeSitesController < ActionController::API
  WORDS = %w[river market engine garden signal harbor window letter forest bridge coffee planet singer doctor mirror
             travel winter orange silver school island castle rocket museum pepper violin candle summer thunder valley].freeze

  def show
    path = "/#{params[:path]}"
    return render(plain: robots) if path == "/robots.txt"

    site = request.host.split(".").first
    site == "shop" ? shop(path) : news(path, site)
  end

  private

  def robots = "User-agent: *\nDisallow: /admin\nCrawl-delay: 0.1\n"

  def news(path, site)
    case path
    when "/"
      page("#{site} front page", essay(site), (1..15).map { |n| "/articles/#{n}?utm_source=front" } +
        [ "/admin/users", "/calendar?month=1", "/old", "/broken", "/file.pdf", "http://shop.localhost:#{request.port}/",
          "http://mirror.localhost:#{request.port}/", "http://169.254.169.254/latest/meta-data/", "http://127.0.0.1:5432/" ])
    when %r{\A/articles/(\d+)\z} then page("Article #{$1}", essay("article-#{$1}"), [ "/", "/articles/#{$1.to_i % 15 + 1}", "/print/#{$1}" ])
    when %r{\A/print/(\d+)\z} then page("Article #{$1} (print)", "#{essay("article-#{$1}")} printed", [ "/" ]) # nearly the same
    when "/calendar" # a trap: there's always a next month
      month = params[:month].to_i
      page("Calendar", "#{essay("calendar")} month #{month}", [ "/calendar?month=#{month + 1}" ])
    when "/old" then redirect_to "/articles/1", status: :moved_permanently
    when "/broken" then render plain: "oops", status: :internal_server_error
    when "/file.pdf" then send_data "%PDF", type: "application/pdf"
    else render plain: "not found", status: :not_found
    end
  end

  def shop(path)
    case path
    when "/" then page("Shop", essay("shop"), (1..10).map { |n| "/products/#{n}" } + [ "/products/99", "http://news.localhost:#{request.port}/articles/3" ])
    when %r{\A/products/([1-9]|10)\z} then page("Product #{$1}", essay("product-#{$1}"), [ "/" ])
    else render plain: "not found", status: :not_found
    end
  end

  # Always the same 600 "random" words for the same name.
  def essay(name)
    random = Random.new(Digest::MD5.hexdigest(name).hex % (2**32))
    Array.new(600) { WORDS.sample(random:) }.join(" ")
  end

  def page(title, text, links)
    html = "<!doctype html><title>#{title}</title><body><p>#{text}</p>#{links.map { |link| %(<a href="#{link}">link</a>) }.join(" ")}</body>"
    render html: html.html_safe if stale?(etag: html)
  end
end
