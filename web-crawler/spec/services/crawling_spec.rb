require "rails_helper"

RSpec.describe Visit do
  before { go_online }

  def fetched = requests.map(&:first).reject { |url| url.end_with?("robots.txt") }

  it "follows links, each page once, however it's written" do
    web["https://a.com/"] = html(words(1), "/b?utm_source=x", "/b#top", "HTTPS://A.com:443/x/../b", "https://c.com/", "mailto:me@a.com")
    web["https://a.com/b"] = html(words(2), "/")
    web["https://c.com/"] = html(words(3), "https://a.com/")
    seed("https://a.com/")
    crawl
    expect(fetched).to contain_exactly("https://a.com/", "https://a.com/b", "https://c.com/")
    expect(Url.pluck(:url, :depth)).to contain_exactly([ "https://a.com/", 0 ], [ "https://a.com/b", 1 ], [ "https://c.com/", 1 ])
    expect(Link.count).to eq(4)
  end

  it "asks robots.txt first and does what it says" do
    web["https://a.com/robots.txt"] = "User-agent: *\nDisallow: /private\nCrawl-delay: 7"
    web["https://a.com/"] = html(words(1), "/private/x")
    seed("https://a.com/")
    crawl
    expect(requests.map(&:first)).to eq([ "https://a.com/robots.txt", "https://a.com/" ])
    expect(Url.find_by(url: "https://a.com/private/x")).to have_attributes(status: "skipped", reason: "robots.txt")
    expect(Host.first.delay).to eq(7)
  end

  it "crawls nothing while robots.txt is broken" do
    web["https://a.com/robots.txt"] = reply(500)
    seed("https://a.com/")
    3.times { crawl(limit: 1) rescue nil }
    expect(fetched).to be_empty
    expect(Host.first).to have_attributes(failures: 3)
    expect(Host.first.next_fetch_at).to be_within(5).of(4.minutes.from_now)
  end

  describe "politeness" do
    it "gives a host to one worker at a time, however many URLs it has" do
      Frontier.add(Array.new(10) { |i| "https://a.com/#{i}" } + [ "https://b.com/" ], depth: 0)
      claims = race(5) { Frontier.claim }
      expect(claims.grep(Exception)).to eq([])
      expect(claims.compact.map { |host, _| host.origin }).to contain_exactly("https://a.com", "https://b.com")
    end

    it "waits between requests, longer for a slow server" do
      Host.create!(origin: "https://a.com", next_fetch_at: Time.current, robots: "", robots_checked_at: Time.current, delay: 2)
      web["https://a.com/"] = reply(200, html("x", "/2"), seconds: 0.1)
      web["https://a.com/2"] = reply(200, html("y"), seconds: 3)
      seed("https://a.com/")
      freeze_time(with_usec: true) do
        described_class.next
        expect(described_class.next).to be(false)
        expect(Host.first.next_fetch_at).to be_within(0.01).of(2.seconds.from_now)
        travel 3.seconds, with_usec: true
        described_class.next
        expect(Host.first.next_fetch_at).to be_within(0.01).of(30.seconds.from_now)
      end
    end

    it "gives a host back when its worker died" do
      seed("https://a.com/")
      Frontier.claim
      expect(Frontier.claim).to be_nil
      travel_to(2.minutes.from_now) { expect(Frontier.claim).to be_present }
    end
  end

  describe "traps" do
    it "leaves an endless calendar" do
      calendar = ->(month) { html("#{words(9, 800)} month #{month}", "/calendar/#{month + 1}") }
      50.times { |month| web["https://a.com/calendar/#{month}"] = calendar.(month) }
      seed("https://a.com/calendar/0")
      crawl
      expect(fetched.size).to eq(2) # the second one looks like the first
    end

    it "stops at a maximum depth, and at a maximum per site" do
      20.times { |i| web["https://a.com/#{i}"] = html(words(i), "/#{i + 1}") }
      seed("https://a.com/0")
      crawl
      expect(fetched.size).to eq(Frontier::MAX_DEPTH + 1)

      stub_const("Frontier::MAX_PER_HOST", 7)
      expect(Frontier.add([ "https://a.com/new" ], depth: 0)).to eq([])
      expect(Frontier.add([ "https://b.com/new" ], depth: 0).size).to eq(1)
    end
  end

  describe "copies" do
    it "recognizes the same and nearly the same text" do
      web["https://a.com/"] = html(words(1, 300))
      web["https://b.com/"] = html(words(1, 300), title: "Other title")
      web["https://c.com/"] = html("#{words(1, 300)} printed today")
      web["https://d.com/"] = html(words(2, 300))
      %w[a b c d].each { |name| seed("https://#{name}.com/") && crawl }
      original = page("https://a.com/").url_id
      expect(%w[a b c d].map { |name| page("https://#{name}.com/").duplicate_of_id }).to eq([ nil, original, original, nil ])
    end

    it "makes a copy an original again when the original is gone" do
      web["https://a.com/"] = html(words(1))
      web["https://b.com/"] = html(words(1))
      %w[a b].each { |name| seed("https://#{name}.com/") && crawl }
      web.delete("https://a.com/")
      travel_to(2.days.from_now) { crawl }
      expect(page("https://a.com/")).to be_nil
      expect(page("https://b.com/").duplicate_of_id).to be_nil
    end
  end

  describe "coming back" do
    let(:url) { seed("https://a.com/") }

    it "comes sooner to pages that change, later to those that don't" do
      web["https://a.com/"] = html("one")
      url
      crawl
      expect(url.reload.interval_seconds).to eq(1.day)
      web["https://a.com/"] = html("two")
      travel_to(25.hours.from_now) { crawl }
      expect(url.reload.interval_seconds).to eq(12.hours)
      travel_to(40.hours.from_now) { crawl }
      expect(url.reload.interval_seconds).to eq(1.day)
      expect(page("https://a.com/").text).to eq("two")
    end

    it "asks 'only if it changed' and saves the download" do
      web["https://a.com/"] = ->(headers) { headers["If-None-Match"] == "v1" ? reply(304) : reply(200, html("one"), { "etag" => "v1" }) }
      url
      crawl
      travel_to(25.hours.from_now) { crawl }
      expect(requests.last.last).to eq("If-None-Match" => "v1")
      expect(url.reload).to have_attributes(interval_seconds: 2.days, etag: "v1", status: "fetched")
    end
  end

  describe "answers that aren't a page" do
    it "treats a redirect as a new URL, and survives a loop" do
      web["https://a.com/"] = reply(301, "", { "location" => "/b" })
      web["https://a.com/b"] = reply(302, "", { "location" => "https://a.com/" })
      url = seed("https://a.com/")
      crawl
      expect(url.reload).to have_attributes(status: "redirected", reason: "https://a.com/b")
      expect(fetched.size).to eq(2)
    end

    it "gives up after 3 errors, with longer and longer pauses" do
      web["https://a.com/"] = reply(500)
      url = seed("https://a.com/")
      crawl
      expect(url.reload.due_at).to be_within(5).of(40.seconds.from_now)
      travel_to(1.hour.from_now) { crawl }
      travel_to(2.hours.from_now) { crawl }
      expect(url.reload).to have_attributes(status: "failed", attempts: 3, due_at: nil, reason: "HTTP 500")
    end

    it "obeys Retry-After, for the whole host" do
      web["https://a.com/"] = reply(429, "", { "retry-after" => "120" })
      seed("https://a.com/")
      2.times { crawl(limit: 1) rescue nil }
      expect(Host.first.next_fetch_at).to be_within(5).of(2.minutes.from_now)
    end

    it "pauses the whole host when it doesn't answer at all" do
      web["https://a.com/"] = Http::Failed.new("timeout")
      seed("https://a.com/")
      2.times { crawl(limit: 1) rescue nil }
      expect(Host.first).to have_attributes(failures: 1)
    end

    it "skips what isn't HTML, and what it may not fetch" do
      web["https://a.com/"] = reply(200, "%PDF", { "content-type" => "application/pdf" })
      web["https://b.com/"] = Http::TooLarge.new("too big")
      web["http://10.0.0.1/robots.txt"] = SafeAddress::Refused.new("private address")
      urls = %w[https://a.com/ https://b.com/ http://10.0.0.1/].map { |url| seed(url) }
      crawl
      expect(urls.map { |url| url.reload.values_at(:status, :reason) }).to eq([ [ "skipped", "not HTML" ], [ "skipped", "too big" ], [ "skipped", "private address" ] ])
    end

    it "respects noindex and nofollow" do
      web["https://a.com/"] = html("x", "/b", head: '<meta name="robots" content="noindex">')
      web["https://a.com/b"] = html("y", "/c", head: '<meta name="robots" content="nofollow">')
      seed("https://a.com/")
      crawl
      expect(page("https://a.com/")).to be_nil
      expect(page("https://a.com/b")).to be_present
      expect(Url.count).to eq(2)
    end
  end

  it "adds the same links from many workers without a deadlock" do
    rounds = Array.new(5) { |round| Array.new(200) { |i| "https://site#{i % 5}.com/#{round}/#{i}" } }
    results = race(5) { rounds.map { |urls| Frontier.add(urls.shuffle, depth: 1).size } }
    expect(results).to eq([ [ 200 ] * 5 ] * 5)
    expect([ Url.count, Host.sum(:urls_count) ]).to eq([ 1000, 1000 ])
  end
end
