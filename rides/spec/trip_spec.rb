# The trip workflow, step by step, against histories written by hand.
RSpec.describe "The trip workflow" do
  let(:input) { { "from" => [ -6.9, 107.6 ], "to" => [ -6.95, 107.65 ], "rider" => "r1" } }
  let(:found) { { "driver" => "bandung-1", "km" => 1.0, "asked" => 1 } }

  # A history in which every activity so far returned what is given, in order.
  def history(*steps)
    events = [ { "type" => "started" } ]
    steps.each.with_index(1) do |(kind, name, outcome), seq|
      if kind == :activity
        events << { "type" => "activity_scheduled", "seq" => seq, "name" => name }
        events << { "type" => "activity_completed", "seq" => seq, "result" => outcome }
      else
        events << { "type" => "timer_started", "seq" => seq, "name" => name }
        events.concat(outcome ? [ { "type" => "signal", "name" => name, "data" => outcome }, { "type" => "timer_cancelled", "seq" => seq } ] : [ { "type" => "timer_fired", "seq" => seq } ])
      end
    end
    events
  end

  def next_step(*steps) = Rides::Runner.decide(Rides::WORKFLOWS["trip"], "t1", input, history(*steps))

  it "rides and charges when the driver says yes" do
    steps = [ [ :activity, "find_driver", found ], [ :activity, "offer", true ], [ :wait, "answer:bandung-1", { "accept" => true } ],
              [ :activity, "assign", true ], [ :wait, "dropped:bandung-1", {} ], [ :activity, "release", true ], [ :activity, "charge", {} ] ]
    expect(next_step(*steps)).to eq([ { "do" => "complete", "result" => { "status" => "completed", "driver" => "bandung-1", "fare" => Rides.fare(input["from"], input["to"]), "tried" => 1 } } ])
    expect(next_step(*steps.first(6)).last).to include("name" => "charge", "args" => [ "t1", "r1", Rides.fare(input["from"], input["to"]) ])
  end

  it "lets the driver go and looks again when a yes can't be assigned any more" do
    steps = [ [ :activity, "find_driver", found ], [ :activity, "offer", true ], [ :wait, "answer:bandung-1", { "accept" => true } ], [ :activity, "assign", false ] ]
    expect(next_step(*steps).last).to include("name" => "release")
    expect(next_step(*steps, [ :activity, "release", true ]).last).to include("name" => "find_driver", "args" => [ input["from"], [ "bandung-1" ], 4 ])
  end

  it "looks further each time nobody is near" do
    steps = [ [ :activity, "find_driver", nil ], [ :wait, nil, nil ], [ :activity, "find_driver", nil ], [ :wait, nil, nil ] ]
    expect(next_step(*steps).last).to include("name" => "find_driver", "args" => [ input["from"], [], 10 ])
  end

  it "gives up after its attempts, and charges nothing" do
    steps = Array.new(Rides::ATTEMPTS) { [ [ :activity, "find_driver", nil ], [ :wait, nil, nil ] ] }.flatten(1)
    expect(next_step(*steps)).to eq([ { "do" => "complete", "result" => { "status" => "no_driver", "tried" => 0 } } ])
  end
end

RSpec.describe Rides::Activities do
  def activities(answers) = described_class.new(shard: ->(name, _) { answers.fetch(name).() }, wallet: ->(_) { {} })

  it "asks every shard near the rider and takes the nearest driver of all" do
    near_line = [ -6.2, 106.83 ]
    picked = activities("jakarta-west" => -> { { "found" => [ { "driver" => "jakarta-1", "km" => 2.0 } ] } },
                        "jakarta-east" => -> { { "found" => [ { "driver" => "jakarta-2", "km" => 0.5 } ] } }).find_driver(near_line, [], 4)
    expect(picked).to eq({ "driver" => "jakarta-2", "km" => 0.5, "asked" => 2 })
  end

  it "makes do with the shards that answer, and fails when none does" do
    near_line = [ -6.2, 106.83 ]
    one_down = activities("jakarta-west" => -> { raise IOError }, "jakarta-east" => -> { { "found" => [ { "driver" => "jakarta-2", "km" => 0.5 } ] } })
    expect(one_down.find_driver(near_line, [], 4)["driver"]).to eq("jakarta-2")
    all_down = activities("jakarta-west" => -> { raise IOError }, "jakarta-east" => -> { raise IOError })
    expect { all_down.find_driver(near_line, [], 4) }.to raise_error(IOError, /no shard/)
  end

  it "sends offers to the driver's home shard, wherever the driver is" do
    asked = []
    run = described_class.new(shard: ->(name, request) { asked << [ name, request["api"] ] && { "ok" => true } }, wallet: ->(_) { {} })
    run.run("offer", [ { "driver" => "jakarta-7" }, "t1" ])
    expect(asked).to eq([ [ Rides::Map.home("jakarta-7"), "offer" ] ])
  end
end
