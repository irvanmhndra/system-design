require "rails_helper"

RSpec.describe SearchLog do
  def counts = Phrase.connection.select_rows("SELECT text, SUM(count)::int FROM phrase_counts JOIN phrases p ON p.id = phrase_id GROUP BY text ORDER BY text").to_h

  it "counts a session once an hour for a phrase" do
    a, b = Array.new(2) { SecureRandom.uuid }
    expect([ [ a, "tea" ], [ a, "tea" ], [ b, "tea" ], [ a, "coffee" ] ].map { |s, p| SearchLog.record(s, p) }).to eq([ true, false, true, true ])
    SearchLog.flush
    expect(counts).to eq("coffee" => 1, "tea" => 2)
    SearchLog.record(SecureRandom.uuid, "tea")
    SearchLog.flush
    expect(counts["tea"]).to eq(3)
  end

  it "adds a batch once, wherever the pipeline crashed" do
    3.times { SearchLog.record(SecureRandom.uuid, "tea") }
    allow(SearchLog).to receive(:add).and_raise(PG::ConnectionBad) # before Postgres
    expect { SearchLog.flush }.to raise_error(PG::ConnectionBad)
    RSpec::Mocks.space.proxy_for(SearchLog).reset
    2.times { SearchLog.record(SecureRandom.uuid, "tea") }

    # After Postgres, before Redis was told: the batch is still there.
    name = Typeahead.redis.call("SMEMBERS", SearchLog.key("batches")).first
    hour, id = name.split(":")
    SearchLog.add(id, Time.at(hour.to_i * 3600).utc, [ [ "tea", 3, 3 ] ])
    SearchLog.flush
    expect(counts).to eq("tea" => 5)
    expect(Typeahead.redis.call("KEYS", SearchLog.key("batch*"))).to eq([])
  end

  it "loses nothing while searches and several pipelines run at once" do
    stop = false
    flushers = Array.new(3) { Thread.new { ActiveRecord::Base.connection_pool.with_connection { SearchLog.flush until stop } } }
    race(6) { |i| 200.times { |n| SearchLog.record("#{i}-#{n}", "phrase #{n % 7}") } }
    stop = true
    flushers.each(&:join)
    SearchLog.flush
    expect(counts.values.sum).to eq(1200)
  end

  it "forgets old counts, and phrases that nobody searches for any more" do
    searched({ old: 5, both: 1 }, hour: 40.days.ago.utc.beginning_of_hour)
    searched({ both: 2 })
    Phrase.update_all(created_at: 2.days.ago)
    SearchLog.prune
    expect(counts).to eq("both" => 2)
    expect(Phrase.pluck(:text)).to eq([ "both" ])
  end
end
