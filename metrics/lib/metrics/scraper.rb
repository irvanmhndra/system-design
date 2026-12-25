module Metrics
  # Asks each program for its numbers. That we ask, and they don't send, has one big
  # advantage: when nobody answers, we know. That is the series `up`.
  class Scraper
    Target = Data.define(:job, :host, :port) do
      def labels = { "job" => job, "instance" => "#{host}:#{port}" }
    end

    # most: a program that suddenly has a series for each user takes everybody else down
    # with it, so it gets nothing at all.
    def initialize(store, targets, timeout: 2, most: 5000)
      @store, @targets, @timeout, @most = store, targets, timeout, most
    end

    # Everybody at the same time, so that one slow program doesn't delay the others.
    def scrape(now)
      @targets.map { |target| Thread.new { scrape_one(target, now) } }.each(&:join)
    end

    private

    def scrape_one(target, now)
      from = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      samples, up = begin
        [ fetch(target), 1 ]
      rescue SystemCallError, IOError, Timeout::Error, Net::ProtocolError, Invalid => error
        warn "#{target.labels["instance"]}: #{error.message}"
        [ [], 0 ]
      end
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - from
      own = [ [ { Labels::NAME => "up" }, up ], [ { Labels::NAME => "scrape_seconds" }, took ] ]
      # Ours win over labels of the same name: a program can't say that it is another one.
      @store.add(now, (samples + own).map { |labels, value| [ labels.merge(target.labels), value ] })
    end

    def fetch(target)
      answer = Net::HTTP.start(target.host, target.port, open_timeout: @timeout, read_timeout: @timeout) { |http| http.get("/metrics") }
      raise Invalid, "answered #{answer.code}" unless answer.code == "200"

      samples = Text.parse(answer.body.dup.force_encoding(Encoding::UTF_8))
      raise Invalid, "#{samples.size} series, #{@most} are allowed" if samples.size > @most

      samples
    end
  end
end
