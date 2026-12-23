RSpec.describe Rides::Engine do
  let(:journal) { Rides::Journal::Memory.new }
  let(:engine) { described_class.new(journal, clock: -> { @now }) }
  # A little workflow: ask, wait for a yes for 5 s, then do it or not.
  let(:code) do
    {
      "ask" => lambda do |w, input|
        name = w.activity("lookup", input["who"])
        answer = w.wait_signal("answer", timeout: 5)
        next { "status" => "no answer" } unless answer

        w.activity("greet", name) if answer["yes"]
        { "status" => answer["yes"] ? "greeted" : "refused", "name" => name }
      end
    }
  end

  before { @now = 1000.0 }

  ACTIVITIES = { "lookup" => ->(who) { who.upcase }, "greet" => ->(name) { "hi #{name}" } }.freeze

  # One worker's turn: a decision, then an activity unless only_decide.
  def work(worker = "w1", only_decide: false)
    if (decision = engine.take_decision(worker))["id"]
      commands = Rides::Runner.decide(code.fetch(decision["type"]), decision["id"], decision["input"], decision["history"])
      engine.decide(decision["id"], decision["token"], commands)
    end
    return if only_decide

    task = engine.take_activity(worker)
    engine.finish_activity(task["id"], task["seq"], task["token"], result: ACTIVITIES.fetch(task["name"]).(*task["args"])) if task["id"]
  end

  def settle(times = 5) = times.times { work }
  def result(id) = engine.describe(id)["result"]
  def types(id) = engine.describe(id)["history"].map { |event| event["type"] }

  it "runs a workflow step by step, and the signal decides" do
    engine.start("a", "ask", { "who" => "ana" })
    settle
    expect(engine.describe("a")["closed"]).to be(false)
    engine.signal("a", "answer", { "yes" => true })
    settle
    expect(result("a")).to eq({ "status" => "greeted", "name" => "ANA" })
    expect(types("a")).to eq(%w[started activity_scheduled activity_completed timer_started signal timer_cancelled activity_scheduled activity_completed completed])
    expect { engine.signal("a", "answer", {}) }.to raise_error(Rides::Refused, /has ended/)
  end

  it "takes a signal that came before anybody waited for it" do
    engine.start("a", "ask", { "who" => "ana" })
    engine.signal("a", "answer", { "yes" => false })
    settle
    expect(result("a")).to eq({ "status" => "refused", "name" => "ANA" })
    expect(types("a")).not_to include("timer_started")
  end

  it "fires the timer, and a later signal doesn't change what happened" do
    engine.start("a", "ask", { "who" => "ana" })
    settle
    @now += 5.1
    engine.tick
    engine.signal("a", "answer", { "yes" => true }) rescue nil # too late: it may already be over
    settle
    expect(result("a")).to eq({ "status" => "no answer" })
  end

  it "starts a workflow once, however often it is asked" do
    expect([ engine.start("a", "ask", {}), engine.start("a", "ask", {}) ].map { |answer| answer["new"] }).to eq([ true, false ])
    expect { engine.start("a b", "ask", {}) }.to raise_error(Rides::Refused)
  end

  it "gives a decision to another worker when the first one dies holding it" do
    engine.start("a", "ask", { "who" => "ana" })
    dead = engine.take_decision("w1")
    expect(engine.take_decision("w2")).to eq({})
    @now += described_class::DECISION_LEASE + 0.1
    engine.tick
    alive = engine.take_decision("w2")
    expect(alive["id"]).to eq("a")
    expect { engine.decide("a", dead["token"], []) }.to raise_error(Rides::Refused, /another worker/)
    expect(engine.overview["expired"]["decisions"]).to eq(1)
  end

  it "decides again when something happens while a worker decides" do
    engine.start("a", "ask", { "who" => "ana" })
    settle
    decision = engine.take_decision("w1") # nothing new: nothing to take
    expect(decision).to eq({})
    engine.signal("a", "answer", { "yes" => false })
    decision = engine.take_decision("w1")
    engine.signal("a", "answer", { "yes" => true }) # arrives while w1 still works on the first
    expect(engine.take_decision("w2")).to eq({}) # not while w1 holds it
    engine.decide("a", decision["token"], Rides::Runner.decide(code["ask"], "a", decision["input"], decision["history"]))
    settle
    expect(result("a")["status"]).to eq("refused") # the first answer counts; the second waits unread
  end

  it "schedules a step once, however often a decision asks for it" do
    engine.start("a", "ask", { "who" => "ana" })
    2.times do
      engine.signal("a", "nudge", {})
      decision = engine.take_decision("w1")
      engine.decide("a", decision["token"], Rides::Runner.decide(code["ask"], "a", decision["input"], decision["history"].first(1)))
    end
    expect(types("a").count("activity_scheduled")).to eq(1)
  end

  it "decides again after a restart what was waiting to be decided" do
    engine.start("a", "ask", { "who" => "ana" })
    journal.wait
    again = described_class.new(journal, clock: -> { @now })
    expect(again.take_decision("w1")["id"]).to eq("a")
  end

  it "tries a failing activity again, waiting longer every time, then gives up" do
    engine.start("a", "ask", { "who" => "ana" })
    work(only_decide: true)
    attempts = []
    loop do
      task = engine.take_activity("w1")
      if task["id"]
        attempts << [ task["attempt"], @now ]
        engine.finish_activity("a", task["seq"], task["token"], error: "down")
      end
      break if types("a").include?("activity_failed")

      @now += 0.1
      engine.tick
    end
    expect(attempts.size).to eq(described_class::MAX_ATTEMPTS)
    waits = attempts.each_cons(2).map { |(_, a), (_, b)| (b - a).round(1) }
    expect(waits.first(5)).to eq([ 0.2, 0.4, 0.8, 1.6, 2.0 ])
    settle
    expect(result("a")).to include("status" => "failed")
  end

  it "turns away the answer of a worker whose activity lease ran out" do
    engine.start("a", "ask", { "who" => "ana" })
    work(only_decide: true)
    slow = engine.take_activity("w1")
    @now += described_class::ACTIVITY_LEASE + 0.1
    engine.tick
    @now += 1
    again = engine.take_activity("w2")
    expect([ again["seq"], again["attempt"] ]).to eq([ slow["seq"], 2 ])
    expect { engine.finish_activity("a", slow["seq"], slow["token"], result: "ANA") }.to raise_error(Rides::Refused, /another worker/)
    engine.finish_activity("a", again["seq"], again["token"], result: "ANA")
  end

  it "keeps its promises across a restart: steps, the waiting activity and the timer" do
    disk = Rides::Journal::Disk.new(File.join(@dir, "journal"), sync: false)
    first = described_class.new(disk, clock: -> { @now })
    first.start("a", "ask", { "who" => "ana" })
    first.start("b", "ask", { "who" => "budi" })
    2.times do
      d = first.take_decision("w1")
      first.decide(d["id"], d["token"], Rides::Runner.decide(code["ask"], d["id"], d["input"], d["history"]))
    end
    task = first.take_activity("w1") # held when the engine dies
    first.finish_activity(task["id"], task["seq"], task["token"], result: "ANA")
    d = first.take_decision("w1")
    first.decide(d["id"], d["token"], Rides::Runner.decide(code["ask"], d["id"], d["input"], d["history"]))
    disk.close

    engine = described_class.new(Rides::Journal::Disk.new(File.join(@dir, "journal"), sync: false), clock: -> { @now })
    expect(engine.overview["timers"]).to eq(1)
    expect(engine.take_activity("w2")["args"]).to eq([ "budi" ])
    @now += 5.1
    engine.tick
    d = engine.take_decision("w2")
    d = engine.take_decision("w2") until d["id"] == "a"
    commands = Rides::Runner.decide(code["ask"], "a", d["input"], d["history"])
    expect(commands).to eq([ { "do" => "complete", "result" => { "status" => "no answer" } } ])
  end

  it "keeps trying a workflow whose code no longer fits its history, and says why" do
    engine.start("a", "ask", { "who" => "ana" })
    settle
    code["ask"] = ->(w, _) { w.activity("greet", "x") } # a deploy that changed the first step
    engine.signal("a", "answer", { "yes" => true })
    decision = engine.take_decision("w1")
    expect { Rides::Runner.decide(code["ask"], "a", decision["input"], decision["history"]) }.to raise_error(Rides::NonDeterministic, /step 1 was activity_scheduled lookup/)
    engine.fail_decision("a", decision["token"], "step 1 changed")
    expect(engine.describe("a")["problem"]).to eq("step 1 changed")
    expect(engine.take_decision("w1")).to eq({})
    @now += described_class::RETRY_DECISION_AFTER + 0.1
    engine.tick
    expect(engine.take_decision("w1")["id"]).to eq("a")
  end

  it "sums up workflows whatever they return" do
    code["plain"] = ->(_, _) { 10 }
    engine.start("a", "plain", {})
    settle
    expect(engine.overview["results"]).to eq({ "done" => 1 })
  end

  it "tells a worker to go when asked to" do
    engine.take_decision("w1")
    engine.kill_worker("w1")
    expect(engine.take_activity("w1")).to eq({ "exit" => true })
    expect { engine.kill_worker("nobody") }.to raise_error(Rides::Refused)
  end
end
