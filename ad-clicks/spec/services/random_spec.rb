require "rails_helper"

# Everything at once, in random order: retries, late clicks, workers that crash in
# the middle of a commit, workers that freeze and wake up, archivers that write
# lines twice. In the end the counts must be exactly the clicks that were accepted.
#
#   ROUNDS=50 bundle exec rspec spec/services/random_spec.rb
RSpec.describe "Random trouble" do
  let(:start) { ClickHelpers::START }

  Integer(ENV.fetch("ROUNDS", 8)).times do |round|
    it "counts every accepted click exactly once (round #{round + 1})" do
      now = start
      at(now)
      ads = Array.new(3) { |i| ad(i + 1).id }
      truth = Hash.new(0)
      sent = []
      generation = 0
      workers = { aggregator: aggregators("g0"), archiver: archivers("g0") }

      150.times do
        case rand(10)
        when 0..4 # clicks, some late, some retried
          batch = Array.new(rand(1..20)) do
            if sent.any? && rand < 0.2 then sent.sample
            else click(ad_id: ads.sample, at: now - (rand < 0.1 ? rand(20_000..200_000) : rand(5000)), country: %w[ID SG][rand(2)])
            end
          end
          ingest(batch).zip(batch).each do |status, sent_click|
            next unless status == "accepted"

            sent << sent_click
            truth[[ sent_click["ad_id"], Pipeline.window_start(Pipeline.ms(Time.iso8601(sent_click["occurred_at"]))), sent_click["country"] ]] += 1
          end
        when 5, 6 then workers.values.flatten.sample(3).each { |consumer| consumer.owned? && consumer.step(block_ms: nil) }
        when 7 # one worker crashes in the middle of a commit
          consumer = workers.values.flatten.select(&:owned?).sample or next
          allow(AdClick).to receive(:add).and_raise(PG::ConnectionBad) if consumer.is_a?(Aggregator)
          allow(consumer).to receive(:advance!).and_raise(PG::ConnectionBad) if consumer.is_a?(Archiver)
          begin
            consumer.step(block_ms: nil)
          rescue PG::ConnectionBad
            nil
          end
          RSpec::Mocks.space.reset_all
        when 8 # everybody froze, new workers take over; the old ones stay around as zombies
          Checkpoint.update_all(lease_until: 1.second.ago)
          generation += 1
          zombies = workers.values.flatten
          workers = { aggregator: aggregators("g#{generation}"), archiver: archivers("g#{generation}") }
          zombies.sample(4).each { |zombie| zombie.step(block_ms: nil) }
        else
          now += rand(500..20_000)
          at(now)
        end
      end

      Checkpoint.update_all(lease_until: 1.second.ago)
      drain(aggregators("end"))
      drain(archivers("end"))
      expect(counts.reject { |_, clicks| clicks.zero? }).to eq(truth)
      expect(Reconcile.call(from_ms: start - 86_400_000, to_ms: now + 60_000).differences).to eq(0)
    end
  end
end
