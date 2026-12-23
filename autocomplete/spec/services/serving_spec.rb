require "rails_helper"

RSpec.describe "Building and changing versions" do
  before { Typeahead.settings.shards = 2 }

  def serving = Serving.row.attributes.values_at("active_id", "previous_id", "target_id")

  it "ranks by recent searches, leaves out rare and blocked phrases" do
    Typeahead.settings.min_count = 3
    Typeahead.settings.half_life_hours = 24
    searched({ "election results" => 100 }, hour: 10.days.ago.utc.beginning_of_hour)
    searched({ "election today" => 10, "election of my neighbour" => 2, "election bad word" => 50 })
    BlockedTerm.create!(term: "bad word")
    nodes
    publish
    expect(suggest("elec")).to eq([ "election today", "election results" ])
    expect(Snapshot.last.phrases).to eq(2) # the blocked one isn't in the files either
  end

  it "never suggests what fewer than MIN_COUNT people typed, however often they did" do
    Typeahead.settings.min_count = 3
    people = Array.new(3) { SecureRandom.uuid }
    hour_passes = -> { Typeahead.redis.call("KEYS", SearchLog.key("seen", "*")).each { |key| Typeahead.redis.call("DEL", key) } }
    5.times do
      SearchLog.record(people[0], "my own address")
      SearchLog.record(people[1], "my own address")
      SearchLog.flush
      hour_passes.call
    end
    people.each { |person| SearchLog.record(person, "my favourite song") }
    SearchLog.flush
    nodes
    publish
    expect(suggest("my")).to eq([ "my favourite song" ])
    SearchLog.record(people[2], "my own address")
    SearchLog.flush
    publish
    expect(suggest("my")).to eq([ "my own address", "my favourite song" ]) # and then every search counts
  end

  it "changes the version only when every node has it" do
    searched({ a: 1, z: 1 })
    first, second = nodes
    v1 = SnapshotBuilder.run.id
    expect(serving).to eq([ nil, nil, v1 ])
    expect(Serving.advance).to be_nil
    first.sync
    expect(Serving.advance).to be_nil
    second.sync
    expect(Serving.advance).to eq(v1)

    searched({ b: 1 })
    v2 = SnapshotBuilder.run.id
    @nodes.each(&:sync)
    expect([ suggest(""), Gateway.instance.suggest("", 5).version ]).to eq([ %w[a z], v1 ]) # loaded, not active yet
    expect(Serving.advance).to eq(v2)
    @nodes.each(&:sync)
    expect(suggest("")).to eq(%w[a b z])
    expect(first.versions).to contain_exactly(v1, v2) # for an API process that hasn't noticed
  end

  it "gives up on a version that a shard can't load, and goes on without one broken replica" do
    searched({ a: 1, z: 1 })
    nodes
    v1 = publish.id
    v2 = SnapshotBuilder.run.id
    File.binwrite(Snapshot.file(v2, 1), "broken")
    @nodes.each(&:sync)
    expect(Node.find_by(shard: 1).error).to include("checksum")
    expect(Serving.advance).to be_nil
    Serving.update_all(target_since: 1.minute.ago)
    expect(Serving.advance).to be_nil
    expect([ serving, Snapshot.find(v2).state ]).to eq([ [ v1, nil, nil ], "failed" ])
    expect(suggest("")).to eq(%w[a z])

    v3 = SnapshotBuilder.run.id
    @nodes.each(&:sync)
    Node.create!(address: "127.0.0.1:1", shard: 1, seen_at: 1.minute.from_now) # alive, but never loads anything
    expect(Serving.advance).to be_nil
    Serving.update_all(target_since: 1.minute.ago)
    expect(Serving.advance).to eq(v3)
  end

  it "refuses a build that lost most of the phrases" do
    searched((1..10).to_h { |i| [ "phrase #{i}", 1 ] })
    nodes
    v1 = publish.id
    Phrase.where.not(text: [ "phrase 1", "phrase 2" ]).delete_all
    rejected = publish
    expect(rejected.reload.attributes.values_at("state", "error")).to eq([ "rejected", "only 2 phrases, the active version has 10" ])
    Phrase.delete_all
    expect(publish.error).to eq("there are no phrases")
    expect(serving).to eq([ v1, nil, nil ])
  end

  it "goes back to an old version and stays there until it is unpinned" do
    searched({ good: 1 })
    nodes
    good = publish.id
    searched({ bad: 9 })
    2.times { publish }
    @nodes.each(&:sync)
    expect(@nodes.first.versions).not_to include(good) # dropped long ago
    Serving.rollback!(good)
    @nodes.each(&:sync)
    expect(Serving.advance).to eq(good)
    expect(suggest("")).to eq([ "good" ])
    publish
    expect(serving.first).to eq(good)
    Serving.update_all(pinned: false)
    publish
    expect(suggest("")).to eq(%w[bad good])
  end

  it "keeps a few versions, and never deletes one in use" do
    Typeahead.settings.keep_snapshots = 1
    searched({ a: 1 })
    nodes
    first = publish.id
    second = publish.id
    third = SnapshotBuilder.run.id # the target; 2 is active, 1 is previous
    expect(Dir.children(Typeahead.settings.snapshot_dir).map(&:to_i)).to contain_exactly(first, second, third)
    @nodes.each(&:sync)
    Serving.advance
    publish
    expect(Snapshot.find(first).state).to eq("deleted")
    expect { Serving.rollback!(first) }.to raise_error(AppError, /deleted/)
  end

  it "builds one version at a time, and cleans up after a builder that died" do
    searched({ a: 1 })
    dead = Snapshot.create!
    during = nil
    allow(Trie).to receive(:build).and_wrap_original do |build, *args, **options|
      during ||= [ race(1) { SnapshotBuilder.run } ] # somebody else tries, in the middle of this one
      build.call(*args, **options)
    end
    expect(SnapshotBuilder.run.state).to eq("ready")
    expect(during).to eq([ [ nil ] ])
    expect(dead.reload.state).to eq("failed")
    expect(SnapshotBuilder.run.state).to eq("ready") # the lock is free again
  end
end
