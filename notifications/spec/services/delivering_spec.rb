require "rails_helper"

RSpec.describe DeliverJob do
  def state(delivery) = delivery.reload.values_at(:status, :reason)

  describe "when a provider fails" do
    it "retries later and later, then gives up" do
      break_provider("pushhub", "down")
      delivery = notify(template("push", channels: %w[push]))
      run_jobs
      expect(delivery.reload).to have_attributes(status: "pending", failures: 1)
      expect(delivery.due_at).to be_between(Time.current, 6.seconds.from_now)

      8.times do |i|
        Breaker.succeeded("pushhub") # keep the breaker out of this one
        travel_to((i + 1).hours.from_now) { tick }
      end
      expect(delivery.reload).to have_attributes(status: "dead", failures: 6, reason: "503 from pushhub")
    end

    it "switches to the other provider when the first is surely not sending it" do
      break_provider("mailpost", "down")
      notify(template("mail"))
      run_jobs
      break_provider("mailpost", nil)
      5.times { Breaker.failed("mailpost") }
      travel_to(1.minute.from_now) { tick }
      expect(messages.pluck(:provider)).to eq([ "sendly" ])
    end

    it "asks the same provider again after a timeout, so nobody gets it twice" do
      break_provider("textly", "timeout")
      delivery = notify(login_code, data: { "code" => "123" })
      run_jobs
      expect(delivery.reload).to have_attributes(status: "pending", provider: "textly")
      5.times { Breaker.failed("textly") }

      travel_to(1.minute.from_now) { tick } # smsgate is free, but we don't know if textly sent it
      expect(messages.pluck(:provider)).to eq([ "textly" ])

      break_provider("textly", nil)
      Breaker.succeeded("textly")
      travel_to(2.minutes.from_now) { tick }
      expect(delivery.reload.status).to eq("sent")
      expect(messages.count).to eq(1)
    end

    it "remembers an unanswered call, also when the same provider then says it's down" do
      break_provider("textly", "timeout") # it did arrive
      notify(login_code, data: { "code" => "123" })
      run_jobs
      break_provider("textly", "down")
      travel_to(30.seconds.from_now) { tick } # a clear "no", but about the second try only
      5.times { Breaker.failed("textly") }
      travel_to(1.minute.from_now) { tick }
      expect(messages.pluck(:provider)).to eq([ "textly" ])
    end

    it "doesn't retry an address that doesn't exist" do
      ana.update!(email: "invalid@example.com")
      delivery = notify(template("mail"))
      run_jobs
      expect(state(delivery)).to eq([ "bounced", "invalid recipient" ])
    end

    it "lets someone look at dead ones and send them again", type: :request do
      delivery = notify(template("mail"))
      delivery.update!(status: "dead", failures: 6, reason: "x")
      api_get "/v1/dead-letters"
      expect(json["dead_letters"].pluck("id")).to eq([ delivery.id ])
      api_post "/v1/dead-letters/#{delivery.id}/retry"
      expect(json["status"]).to eq("pending")
      run_jobs
      expect(delivery.reload.status).to eq("sent")
      api_post "/v1/dead-letters/#{delivery.id}/retry"
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "when a worker dies" do
    it "picks the delivery up again after its lease" do
      delivery = notify(login_code, data: { "code" => "1" }, send_at: nil)
      DispatchJob.new.perform
      Sidekiq::Job.clear_all # Redis lost the job
      tick
      expect(delivery.reload.status).to eq("queued")
      delivery.update_columns(expires_at: nil)
      travel_to(16.minutes.from_now) { tick }
      expect(delivery.reload.status).to eq("sent")
    end

    it "ignores a worker that wakes up after its lease ran out" do
      delivery = notify(template("mail"))
      Sidekiq::Job.clear_all
      DispatchJob.new.perform
      # Worker 1 hangs inside the provider call. Meanwhile its lease runs out
      # and worker 2 gets it done.
      calls = 0
      allow(Providers).to receive(:deliver).and_wrap_original do |original, *args, **options|
        calls += 1
        if calls == 1
          travel_to(3.minutes.from_now) { DispatchJob.new.perform && described_class.new.perform(delivery.id) }
          raise Providers::Unavailable, "too late"
        end
        original.call(*args, **options)
      end
      described_class.new.perform(delivery.id)
      expect(delivery.reload).to have_attributes(status: "sent", failures: 1, claims: 2) # the lost lease, not the late answer
    end

    it "doesn't let the late worker touch an attempt that's still running" do
      delivery = notify(template("mail"))
      Sidekiq::Job.clear_all
      DispatchJob.new.perform
      allow(Providers).to receive(:deliver) do
        travel_to(3.minutes.from_now) { DispatchJob.new.perform && described_class.new.send(:claim, delivery.id) }
        raise Providers::Unavailable, "too late"
      end
      described_class.new.perform(delivery.id)
      expect(delivery.reload).to have_attributes(status: "sending", failures: 1, claims: 2) # the lost lease, not the late answer
    end

    it "doesn't send when the lease ran out before the call" do
      5.times { Breaker.failed("sendly") }
      delivery = notify(template("mail"))
      Sidekiq::Job.clear_all
      DispatchJob.new.perform
      # Worker 1 stops for 3 minutes between choosing a provider and calling it.
      # Worker 2 finds that provider down and sends through the other one.
      stopped = false
      allow(Throttle).to receive(:wait_for).and_wrap_original do |original, *args, **options|
        next original.call(*args, **options) if stopped

        stopped = true
        Breaker.succeeded("sendly")
        5.times { Breaker.failed("mailpost") }
        travel_to(3.minutes.from_now) { DispatchJob.new.perform && described_class.new.perform(delivery.id) }
        0
      end
      described_class.new.perform(delivery.id)
      expect(messages.pluck(:provider)).to eq([ "sendly" ])
    end

    it "gives up on a message that kills every worker" do
      delivery = notify(template("mail"))
      Sidekiq::Job.clear_all
      allow(Providers).to receive(:deliver).and_raise(NoMemoryError)
      10.times do |i|
        travel_to((i * 10).minutes.from_now) do
          DispatchJob.new.perform
          Sidekiq::Job.clear_all
          described_class.new.perform(delivery.id)
        rescue NoMemoryError
          nil
        end
      end
      expect(delivery.reload).to have_attributes(status: "dead", failures: Delivery::MAX_FAILURES)
    end

    it "sends once when the same job runs 5 times at once" do
      delivery = notify(template("mail"))
      DispatchJob.new.perform
      calls = Queue.new
      allow(Providers).to receive(:deliver).and_wrap_original { |original, *args, **options| calls << 1 && original.call(*args, **options) }
      race(5) { described_class.new.perform(delivery.id) }
      expect(calls.size).to eq(1)
    end
  end

  it "hands each delivery to one dispatcher, however many run" do
    30.times { notify(template("mail")) }
    Sidekiq::Job.clear_all
    race(4) { DispatchJob.new.perform }
    expect(described_class.jobs.map { |job| job["args"] }.uniq.size).to eq(30)
    expect(described_class.jobs.size).to eq(30)
  end

  it "stops filling a queue that's already full" do
    2.times { notify(template("mail")) }
    allow(Sidekiq::Queue).to receive(:new).and_return(instance_double(Sidekiq::Queue, size: DispatchJob::MAX_QUEUED - 1))
    DispatchJob.new.perform
    expect(Delivery.group(:status).count).to eq("queued" => 1, "pending" => 1)
  end

  describe "the rules" do
    it "respects an opt-out made while the message was waiting" do
      delivery = notify(sale)
      Preference.create!(user: ana, category: "marketing", channel: "email", enabled: false)
      run_jobs
      expect(state(delivery)).to eq(%w[skipped opted_out])
    end

    it "skips channels the user has no address for, and codes that are too old" do
      ana.update!(phone: nil)
      expect(state(notify(login_code, data: { "code" => "1" }).tap { run_jobs })).to eq(%w[skipped no_address])
      ana.update!(phone: "+62")
      delivery = notify(login_code, data: { "code" => "1" })
      travel_to(6.minutes.from_now) { run_jobs }
      expect(state(delivery)).to eq(%w[skipped expired])
    end

    it "waits out quiet hours in the user's time zone, except for login codes" do
      ana.update!(quiet_from: 22, quiet_to: 7)
      travel_to(Time.utc(2026, 12, 22, 16)) do # 23:00 in Jakarta
        code = notify(login_code, data: { "code" => "1" })
        delivery = notify(template("mail"))
        run_jobs
        expect(code.reload.status).to eq("sent")
        expect(delivery.reload).to have_attributes(status: "pending", reason: "quiet_hours", failures: 0, due_at: Time.utc(2026, 12, 23, 0))
      end
      travel_to(Time.utc(2026, 12, 23, 0, 1)) { tick }
      expect(messages.count).to eq(2)
    end

    it "sends at most 3 marketing messages a day" do
      deliveries = Array.new(4) { notify(sale) }
      run_jobs
      expect(deliveries.map { |delivery| delivery.reload.status }.tally).to eq("sent" => 3, "skipped" => 1)
      travel_to(25.hours.from_now) { notify(sale) && tick }
      expect(messages.count).to eq(4)
    end

    it "never goes over the cap with many workers at once" do
      expect(race(10) { |i| FrequencyCap.take?(1, "d#{i}") }.count(true)).to eq(3)
      expect(FrequencyCap.take?(2, "same") && FrequencyCap.take?(2, "same")).to be(true)
    end
  end

  describe Throttle do
    it "lets a second's worth through, then says how long to wait" do
      freeze_time(with_usec: true) do
        waits = Array.new(12) { described_class.wait_for("x", per_second: 10) }
        expect(waits.count(&:zero?)).to eq(10)
        expect(waits.last).to be_within(0.001).of(0.1)
        travel 0.5.seconds, with_usec: true
        expect(Array.new(6) { described_class.wait_for("x", per_second: 10) }.count(&:zero?)).to eq(5)
      end
    end
  end

  describe Breaker do
    it "opens after 5 failures, then lets exactly one call test the provider" do
      4.times { described_class.failed("x") }
      expect(described_class.allow?("x")).to be(true)
      described_class.failed("x")
      expect(described_class.allow?("x")).to be(false)

      Sidekiq.redis { |redis| redis.call("DEL", "breaker:x:closed_to_calls") } # 30 seconds later
      expect(race(5) { described_class.allow?("x") }.count(true)).to eq(1)
      described_class.succeeded("x")
      expect(described_class.allow?("x")).to be(true)
    end
  end

  it "waits without counting a failure when every provider is out" do
    Providers::FOR["email"].each { |provider| 5.times { Breaker.failed(provider) } }
    delivery = notify(template("mail"))
    run_jobs
    expect(delivery.reload).to have_attributes(status: "pending", reason: "no provider available", failures: 0)
  end
end
