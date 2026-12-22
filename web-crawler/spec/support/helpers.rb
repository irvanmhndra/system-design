module CrawlHelpers
  def json = JSON.parse(response.body)
  def error_code = json.dig("error", "code")
  def auth = { "Authorization" => "Bearer #{Rails.configuration.x.api_key}" }

  # A pretend internet: web["https://a.com/"] = "<html>" or a Http::Response.
  # Anything not in it is a 404. `requests` is what was asked for.
  def web = @web ||= {}
  def requests = @requests ||= []

  def go_online
    allow(Http).to receive(:get) do |url, headers = {}|
      requests << [ url, headers ]
      answer = web[url]
      answer = answer.call(headers) if answer.is_a?(Proc)
      raise answer if answer.is_a?(Exception)

      answer.is_a?(Http::Response) ? answer : reply(answer ? 200 : 404, answer || "")
    end
  end

  def reply(status, body = "", headers = {}, seconds: 0.0)
    Http::Response.new(status:, headers: { "content-type" => "text/html" }.merge(headers), body:, seconds:)
  end

  def html(text, *links, title: "T", head: "")
    "<title>#{title}</title>#{head}<body>#{text} #{links.map { |link| %(<a href="#{link}">x</a>) }.join}</body>"
  end

  def words(seed, count = 200) = Random.new(seed).then { |random| Array.new(count) { "w#{random.rand(5000)}" } }.join(" ")

  def seed(url) = Url.find(Frontier.add([ url ], depth: 0).first)
  def page(url) = Page.find_by(url_id: Url.find_by(url:))

  # Works until nothing is due, without waiting for the politeness delay.
  def crawl(limit: 200)
    limit.times do
      Host.update_all(next_fetch_at: Time.current)
      return unless Visit.next
    end
    raise "still not finished"
  end

  # Runs the block in N threads released at the same moment, each with its own
  # connection, and returns each thread's result (or the error it raised).
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          begin
            yield index
          rescue StandardError => e
            e
          end
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |c| c.include CrawlHelpers }
