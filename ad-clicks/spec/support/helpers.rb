module ClickHelpers
  WINDOW = 60_000
  # A moment at the start of a window, so specs know which window a click is in.
  START = 1_798_000_020_000

  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]

  def advertiser(name = "Acme")
    @advertisers ||= {}
    @advertisers[name] ||= Advertiser.create_with_key!(name:)
  end

  def key(name = "Acme") = advertiser(name).last
  def auth(name = "Acme") = { "Authorization" => "Bearer #{key(name)}" }
  def ad(number = 1, owner: "Acme") = @ads&.dig(owner, number) || ((@ads ||= Hash.new { |hash, k| hash[k] = {} })[owner][number] = advertiser(owner).first.ads.create!(name: "#{owner} #{number}"))

  def api_get(path, as: "Acme") = get(path, headers: auth(as))
  def api_post(path, params = {}, as: "Acme") = post(path, params:, headers: auth(as), as: :json)

  # The time stands still unless a spec moves it.
  def at(ms) = Pipeline.clock = -> { ms }

  def click(ad_id: ad.id, at: START, country: "ID", id: SecureRandom.uuid)
    { "click_id" => id, "ad_id" => ad_id, "occurred_at" => Pipeline.time(at).iso8601(3), "country" => country }
  end

  def ingest(*clicks) = Ingest.call(clicks.flatten).map { |result| result[:status] }

  def aggregators(owner = "a") = Array.new(Pipeline.settings.partitions) { |p| Aggregator.new(p, owner:).tap(&:claim) }
  def archivers(owner = "a") = Array.new(Pipeline.settings.partitions) { |p| Archiver.new(p, owner:).tap(&:claim) }

  # Runs every consumer until the log is empty.
  def drain(consumers) = loop { break if consumers.sum { |consumer| consumer.owned? ? consumer.step(block_ms: nil) : 0 }.zero? }

  def counts = AdClick.pluck(:ad_id, :window_start, :country, :clicks).to_h { |a, w, c, n| [ [ a, Pipeline.ms(w), c ], n ] }
  def total = AdClick.sum(:clicks)
  def late = AdClick.sum(:late_clicks)

  # Runs the block in N threads released at the same moment, each with its own connection.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          yield index
        rescue StandardError => e
          e
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |config| config.include ClickHelpers }
