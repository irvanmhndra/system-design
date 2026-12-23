require "rails_helper"

RSpec.describe "Logging service" do
  let!(:orders) { Service.register!("orders").last }
  let!(:payments) { Service.register!("payments").last }

  def ship(key, logs, **headers)
    post "/v1/logs", params: { logs: }, as: :json, headers: { "Authorization" => "Bearer #{key}", **headers }
  end

  # Like a real client: event_id and ts are fixed when the event happens.
  def log(message, level: "info", **extra) = { event_id: SecureRandom.uuid, ts: Time.current.iso8601(6), level:, message:, **extra }
  def flush = FlushLogsJob.perform_now(consumer: "test")

  describe "ingest" do
    it "accepts fast (202) and stores later, in a batch" do
      ship(orders, [ log("order created"), log("order paid") ])
      expect(response).to have_http_status(:accepted)
      expect(json).to eq("accepted" => 2, "rejected" => [])
      expect(LogEntry.count).to eq(0) # only buffered so far
      expect(LogBuffer.backlog).to eq(2)

      flush
      expect(LogEntry.pluck(:service, :message)).to contain_exactly([ "orders", "order created" ], [ "orders", "order paid" ])
      expect(LogBuffer.backlog).to eq(0)
    end

    it "accepts NDJSON, the format log shippers stream" do
      body = [ log("a"), log("b") ].map(&:to_json).join("\n")
      post "/v1/logs", params: body, headers: { "Authorization" => "Bearer #{orders}", "Content-Type" => "application/x-ndjson" }
      expect(json["accepted"]).to eq(2)
    end

    it "rejects bad entries one by one without failing the batch" do
      ship(orders, [ log("ok"), log("x", level: "loud"), { level: "info" }, log("future").merge(ts: 2.hours.from_now.iso8601),
                     log("ancient").merge(ts: 30.days.ago.iso8601) ])
      expect(json["accepted"]).to eq(1)
      expect(json["rejected"]).to eq([ { "index" => 1, "reason" => "invalid_level" }, { "index" => 2, "reason" => "missing_message" },
                                       { "index" => 3, "reason" => "clock_skew" }, { "index" => 4, "reason" => "outside_retention" } ])
    end

    it "stores what Postgres can't hold as text without the odd bytes, so one entry can't block its batch" do
      ship(orders, [ log("fine"), log("nul \u0000 here", attributes: { "a\u0000" => [ "b\u0000" ] }, trace_id: "t\u0000") ])
      flush
      expect(LogEntry.pluck(:message)).to contain_exactly("fine", "nul  here")
      expect(LogBuffer.backlog).to eq(0)
    end

    it "accepts lines that aren't valid UTF-8" do
      post "/v1/logs", params: %({"level":"info","message":"caf\xE9"}\n).b,
           headers: { "Authorization" => "Bearer #{orders}", "Content-Type" => "application/x-ndjson" }
      expect(response).to have_http_status(:accepted)
      flush
      expect(LogEntry.pluck(:message)).to eq([ "caf\uFFFD" ])
    end

    it "requires a valid API key" do
      ship("lk_nope", [ log("hi") ])
      expect(response).to have_http_status(:unauthorized)
    end

    it "rate limits per service, counting entries not requests" do
      Service.find_by!(name: "orders").update!(rate_limit_per_minute: 3)
      ship(orders, [ log("1"), log("2"), log("3") ])
      ship(orders, [ log("4") ])
      expect(response).to have_http_status(:too_many_requests)
      ship(payments, [ log("other services are unaffected") ])
      expect(response).to have_http_status(:accepted)
    end

    it "pushes back (503) when the buffer is full instead of eating memory" do
      stub_const("LogBuffer::MAX_BACKLOG", 2)
      ship(orders, [ log("1"), log("2") ])
      ship(orders, [ log("3") ])
      expect(response).to have_http_status(:service_unavailable)
      expect(json.dig("error", "code")).to eq("buffer_full")
    end
  end

  describe "delivery guarantees" do
    it "stores a retried batch once (event_id + ts de-duplication)" do
      batch = [ log("charged card") ]
      2.times { ship(payments, batch) } # client timed out and retried
      flush
      expect(LogEntry.count).to eq(1)
    end

    it "can't de-duplicate entries without ts: the server's clock differs per retry" do
      batch = [ { event_id: SecureRandom.uuid, level: "info", message: "no timestamp" } ]
      ship(payments, batch)
      travel(1.second) { ship(payments, batch) }
      flush
      expect(LogEntry.count).to eq(2) # why clients must send ts (see Logs::Ingest)
    end

    it "loses nothing when a flusher crashes mid-batch: another one claims its entries" do
      ship(orders, [ log("survives the crash") ])
      expect { LogBuffer.consume(consumer: "doomed") { raise "process killed" } }.to raise_error("process killed")
      expect(LogEntry.count).to eq(0)

      flush # too early: the entry is still "owned" by the dead consumer
      expect(LogEntry.count).to eq(0)

      travel (LogBuffer::CLAIM_AFTER_MS / 1000 + 1).seconds do
        # Redis tracks idle time on its own clock, so pretend it's been long enough.
        stub_const("LogBuffer::CLAIM_AFTER_MS", 0)
        flush
      end
      expect(LogEntry.pluck(:message)).to eq([ "survives the crash" ])
    end
  end

  describe "search" do
    before do
      trace = "trace-abc"
      ship(orders, [ log("order 42 created", trace_id: trace), log("inventory low for sku 7", level: "warn") ])
      ship(payments, [ log("payment for order 42 declined", level: "error", trace_id: trace) ])
      flush
    end

    def search(**params)
      get "/v1/logs", params: params
      json["logs"]
    end

    it "filters by service, by minimum level, and by full text" do
      expect(search(service: "orders").size).to eq(2)
      expect(search(level: "warn").pluck("message")).to contain_exactly("inventory low for sku 7", "payment for order 42 declined")
      expect(search(q: "order 42").pluck("service")).to contain_exactly("orders", "payments")
      expect(search(q: "declined -order").size).to eq(0) # websearch syntax: "-word" excludes
    end

    it "follows one request across services by trace id" do
      get "/v1/traces/trace-abc"
      expect(json["services"]).to eq(%w[orders payments])
      expect(json["logs"].pluck("message")).to eq([ "order 42 created", "payment for order 42 declined" ])
    end

    it "pages with a cursor, newest first, without repeats" do
      get "/v1/logs", params: { limit: 2 }
      first = json
      get "/v1/logs", params: { limit: 2, cursor: first["next_cursor"] }
      second = json
      ids = (first["logs"] + second["logs"]).pluck("id")
      expect(ids.uniq.size).to eq(3)
      expect(second["next_cursor"]).to be_nil
    end

    it "refuses unbounded queries" do
      get "/v1/logs", params: { since: 30.days.ago.iso8601 }
      expect(json.dig("error", "code")).to eq("range_too_large")
    end

    it "summarises entries per service and level" do
      get "/v1/stats"
      expect(json.dig("services", "payments", "error")).to eq(1)
      expect(json.dig("services", "orders", "warn")).to eq(1)
    end
  end

  describe "retention" do
    it "creates partitions ahead and drops expired days whole" do
      today = Date.current
      Partitions.create_for(today - 20)
      Partitions.maintain!(today:, retention_days: 7)

      days = Partitions.existing
      expect(days).to include(today, today + Partitions::AHEAD)
      expect(days).not_to include(today - 20) # DROP TABLE, not DELETE
    end
  end
end
