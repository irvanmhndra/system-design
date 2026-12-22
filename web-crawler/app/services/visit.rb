# Fetches one URL and decides what it means.
class Visit
  MAX_ATTEMPTS = 3
  ROBOTS_FRESH_FOR = 24.hours
  INTERVAL = (1.hour.to_i..30.days.to_i)
  MAX_HOST_PAUSE = 1.day

  # Does one piece of work. Returns false if there was none.
  def self.next
    host, url = Frontier.claim
    return false unless host

    new(host, url).call
    true
  end

  def initialize(host, url)
    @host = host
    @url = url
  end

  def call
    # robots.txt is a request like any other, so it takes a turn of its own.
    return fetch_robots if @host.robots_checked_at.nil? || @host.robots_checked_at < ROBOTS_FRESH_FOR.ago

    unless Robots.new(@host.robots).allow?(@url.url)
      never_again("skipped", "robots.txt")
      return free_host(0) # nothing was fetched, no need to wait
    end
    fetch
  rescue SafeAddress::Refused => e
    never_again("skipped", e.message)
    free_host(0)
  end

  private

  def fetch_robots
    response = Http.get("#{@host.origin}/robots.txt")
    case response.status
    when 200..299 then save_robots(response.body.force_encoding("UTF-8").scrub("").delete("\u0000"))
    # "There is none" means everything is allowed. "Our server is broken" doesn't.
    when 300..499 then save_robots("")
    else host_failed
    end
  rescue Http::TooLarge
    save_robots("")
  rescue Http::Failed
    host_failed
  end

  def save_robots(text)
    @host.update!(robots: text, robots_checked_at: Time.current, delay: Robots.new(text).delay || 1.0)
    free_host(@host.delay)
  end

  def fetch
    response = Http.get(@url.url, { "If-None-Match" => @url.etag, "If-Modified-Since" => @url.last_modified }.compact)
    handle(response)
    # A slow answer means a struggling server: give it ten times as long to rest.
    free_host([ @host.delay, response.seconds * 10 ].max)
  rescue Http::TooLarge => e
    never_again("skipped", e.message)
    free_host(@host.delay)
  rescue Http::Failed => e
    try_later(e.message)
    host_failed
  end

  def handle(response)
    case response.status
    when 200 then response.html? ? save_page(response) : never_again("skipped", "not HTML")
    when 304 then visit_again(changed: false)
    when 301, 302, 303, 307, 308
      target = NormalizeUrl.call(response.headers["location"], base: @url.url)
      # Same depth: a redirect isn't a click. A loop ends by itself, because a
      # URL we know isn't added again.
      Frontier.add([ target ], depth: @url.depth) if target
      never_again("redirected", target)
    when 404, 410
      forget_page
      never_again("gone", "HTTP #{response.status}")
    when 429, 503
      try_later("HTTP #{response.status}")
      @host.delay = [ response.headers["retry-after"].to_i.clamp(0, 1.hour.to_i), 30, @host.delay ].max # for this time only
    else try_later("HTTP #{response.status}")
    end
  end

  def save_page(response)
    parsed = ParsePage.call(response.body, @url.url)
    text_hash = Digest::SHA256.hexdigest(parsed.text)
    old = Page.find_by(url_id: @url.id)
    return visit_again(changed: false, response:) if old&.text_hash == text_hash

    simhash = Simhash.of(parsed.text)
    duplicate_of_id = original_of(text_hash, simhash)
    # The links of a copy aren't followed. That ends most crawler traps: a
    # calendar with a "next month" link forever is the same empty page forever.
    links = duplicate_of_id ? [] : Frontier.add(parsed.links, depth: @url.depth + 1)

    Page.transaction do
      if parsed.index?
        Page.upsert({ url_id: @url.id, title: parsed.title, text: parsed.text, text_hash:, duplicate_of_id:,
                      simhash: simhash && Simhash.to_signed(simhash), bands: simhash ? Simhash.bands(simhash) : [] })
      else
        forget_page
      end
      Link.where(from_id: @url.id).delete_all
      Link.insert_all(links.sort.map { |to_id| { from_id: @url.id, to_id: } }) if links.any?
    end
    visit_again(changed: old.present?, response:)
  end

  def original_of(text_hash, simhash)
    Page.where(text_hash:, duplicate_of_id: nil).where.not(url_id: @url.id).minimum(:url_id) ||
      (simhash && Simhash.near(simhash, except: @url.id))
  end

  # Copies of it become originals again (the foreign key sets them to NULL).
  def forget_page = Page.where(url_id: @url.id).delete_all

  # News changes every hour, an old article never does. Changed since last time?
  # Come back twice as soon. Not changed? Wait twice as long.
  def visit_again(changed:, response: nil)
    first = @url.fetched_at.nil?
    interval = first ? @url.interval_seconds : (changed ? @url.interval_seconds / 2 : @url.interval_seconds * 2)
    interval = interval.clamp(INTERVAL)
    @url.update!(status: "fetched", reason: nil, attempts: 0, fetched_at: Time.current, interval_seconds: interval, due_at: interval.seconds.from_now,
                 etag: response ? response.headers["etag"]&.scrub : @url.etag, last_modified: response ? response.headers["last-modified"]&.scrub : @url.last_modified)
  end

  def never_again(status, reason) = @url.update!(status:, reason:, due_at: nil, fetched_at: Time.current)

  def try_later(reason)
    attempts = @url.attempts + 1
    return @url.update!(status: "failed", reason:, attempts:, due_at: nil) if attempts >= MAX_ATTEMPTS

    @url.update!(reason:, attempts:, due_at: (10 * (4**attempts)).seconds.from_now)
  end

  def free_host(seconds) = Host.where(id: @host.id).update_all(next_fetch_at: seconds.seconds.from_now, failures: 0)

  # The whole site is unreachable, so stop trying its other 500 pages too.
  # 1, 2, 4... minutes, up to a day.
  def host_failed
    pause = [ (2**[ @host.failures, 12 ].min).minutes, MAX_HOST_PAUSE ].min
    Host.where(id: @host.id).update_all([ "next_fetch_at = ?, failures = failures + 1", pause.from_now ])
  end
end
