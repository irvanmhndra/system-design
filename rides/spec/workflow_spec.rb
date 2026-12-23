RSpec.describe Rides::Context do
  def decide(code, history) = Rides::Runner.decide(code, "w", {}, history)
  def event(type, **fields) = { "type" => type }.merge(fields.transform_keys(&:to_s))

  let(:code) { ->(w, _) { [ w.activity("a"), w.activity("b", 1) ] } }

  it "turns the first step the history doesn't have into a command, and stops there" do
    expect(decide(code, [ event("started") ])).to eq([ { "do" => "activity", "seq" => 1, "name" => "a", "args" => [] } ])
    history = [ event("started"), event("activity_scheduled", seq: 1, name: "a"), event("activity_completed", seq: 1, result: 7) ]
    expect(decide(code, history)).to eq([ { "do" => "activity", "seq" => 2, "name" => "b", "args" => [ 1 ] } ])
  end

  it "asks for nothing new while a step is still going on" do
    expect(decide(code, [ event("started"), event("activity_scheduled", seq: 1, name: "a") ])).to eq([])
  end

  it "returns the same every time it runs over the same history" do
    history = [ event("started"), event("activity_scheduled", seq: 1, name: "a"), event("activity_completed", seq: 1, result: 7),
                event("activity_scheduled", seq: 2, name: "b"), event("activity_completed", seq: 2, result: 8) ]
    3.times { expect(decide(code, history)).to eq([ { "do" => "complete", "result" => [ 7, 8 ] } ]) }
  end

  it "says when the code took another step than its history has" do
    history = [ event("started"), event("activity_scheduled", seq: 1, name: "z") ]
    expect { decide(code, history) }.to raise_error(Rides::NonDeterministic, "step 1 was activity_scheduled z when this workflow ran, and is now activity_scheduled a")
  end

  it "gives a signal only to a wait for its name, and only once" do
    waiter = ->(w, _) { [ w.wait_signal("x", timeout: 9), w.wait_signal("x", timeout: 9) ] }
    history = [ event("started"), event("signal", name: "y", data: 1), event("signal", name: "x", data: 2) ]
    expect(decide(waiter, history)).to eq([ { "do" => "timer", "seq" => 2, "seconds" => 9, "name" => "x" } ])
  end

  it "lets whichever came first in the history win, the signal or the timer" do
    waiter = ->(w, _) { w.wait_signal("x", timeout: 9) }
    started = [ event("started"), event("timer_started", seq: 1, name: "x") ]
    expect(decide(waiter, started + [ event("timer_fired", seq: 1), event("signal", name: "x", data: 1) ]).last).to eq({ "do" => "complete", "result" => nil })
    expect(decide(waiter, started + [ event("signal", name: "x", data: 1), event("timer_fired", seq: 1) ])).to eq([ { "do" => "complete", "result" => 1 } ])
    expect(decide(waiter, started + [ event("signal", name: "x", data: 1) ])).to eq([ { "do" => "cancel_timer", "seq" => 1 }, { "do" => "complete", "result" => 1 } ])
  end

  it "lets running workflows keep the old way when the code changes" do
    changed = lambda do |w, _|
      next [ w.activity("a") ] if w.version("skip-b", 1).zero?

      [ w.activity("a"), "no b" ]
    end
    old = [ event("started"), event("activity_scheduled", seq: 1, name: "a") ]
    expect(decide(changed, old)).to eq([])
    expect(decide(changed, [ event("started") ])).to eq([
      { "do" => "marker", "seq" => 1, "change" => "skip-b", "version" => 1 },
      { "do" => "activity", "seq" => 2, "name" => "a", "args" => [] }
    ])
    newer = [ event("started"), event("marker", seq: 1, change: "skip-b", version: 1), event("activity_scheduled", seq: 2, name: "a"), event("activity_completed", seq: 2, result: 5) ]
    expect(decide(changed, newer)).to eq([ { "do" => "complete", "result" => [ 5, "no b" ] } ])
  end

  it "ends the workflow as failed when an activity failed for good and nobody caught it" do
    history = [ event("started"), event("activity_scheduled", seq: 1, name: "a"), event("activity_failed", seq: 1, error: "down") ]
    expect(decide(code, history)).to eq([ { "do" => "complete", "result" => { "status" => "failed", "error" => "a: down" } } ])
  end
end
