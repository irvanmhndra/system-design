require "rails_helper"

RSpec.describe Rules do
  it "reads the file of the app" do
    expect(described_class.current.all.map(&:name)).to include("search", "login-account")
  end

  it "takes changes without a restart, and keeps the old rules when the new ones are wrong" do
    rules({ algorithm: "sliding_log", limit: 1 })
    expect(allowed(5)).to eq(1)
    path = Limits.settings.rules_file
    good = File.read(path)
    File.write(path, good.sub("limit: 1", "limit: 3"))
    expect(allowed(5)).to eq(2)
    [ "rules: [", "", "rules: 5", good.sub("sliding_log", "slidding_log"), good.sub("limit: 1", "limit: ten"), good.sub("limit: 1", "plans: { x: 5 }") ].each do |bad|
      File.write(path, bad)
      expect(described_class.current.all.first.limit).to eq(3), bad
    end
    File.delete(path)
    expect(described_class.current.all.first.limit).to eq(3)
  end

  it "doesn't start with rules that are wrong" do
    good = { "name" => "a", "for" => "*", "by" => "ip", "algorithm" => "token_bucket", "limit" => 5, "per" => "1s" }
    expect(Rule.new(good).window_ms).to eq(1000)
    { "name" => "A b", "for" => nil, "by" => "shoe size", "algorithm" => "magic", "limit" => 0, "per" => "soon", "burst" => 1.5, "cost" => 6, "without_redis" => "pray", "limitt" => 5, "plans" => { "x" => { "limit" => 1, "burst" => 0 } } }.each do |field, value|
      expect { Rule.new(good.merge(field => value)) }.to raise_error(Rule::Invalid), field
    end
    expect { Rule.new(good.merge("algorithm" => "sliding_log", "burst" => 5)) }.to raise_error(Rule::Invalid, /token_bucket/)
    expect { Rule.new(good.merge("algorithm" => "concurrency", "cost" => 2)) }.to raise_error(Rule::Invalid, /cost/)
    expect { described_class.new("rules" => [ good, good ]) }.to raise_error(Rule::Invalid, /two rules/)
  end
end
