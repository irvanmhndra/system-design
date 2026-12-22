require "rails_helper"

RSpec.describe "Sync" do
  def cursor(user) = user.reload.change_seq

  it "tells a device what changed since it last asked" do
    file = new_file(ana, "v1")
    seen = cursor(ana)
    expect(changes(ana, after: seen)).to eq([])

    upload(ana, "v2", node_id: file.id, base_version: 1)
    expect(changes(ana, after: seen)).to eq([ [ "upserted", file.id ] ])
    expect(json["changes"].first["node"]).to include("version" => 2)
    expect(json).to include("cursor" => seen + 1, "has_more" => false)
  end

  it "pages, and rejects a cursor that isn't a number" do
    3.times { |i| new_folder(ana, "f#{i}") }
    api_get "/v1/changes", ana, params: { limit: 2 }
    expect(json).to include("cursor" => 2, "has_more" => true)
    api_get "/v1/changes", ana, params: { limit: 2, cursor: 2 }
    expect(json).to include("cursor" => 3, "has_more" => false)
    api_get "/v1/changes", ana, params: { cursor: "x" }
    expect(error_code).to eq("invalid_cursor")
  end

  it "reports trashed items as removed" do
    folder = new_folder(ana, "Docs")
    seen = cursor(ana)
    api_delete "/v1/nodes/#{folder.id}", ana
    expect(changes(ana, after: seen)).to eq([ [ "removed", folder.id ] ])
  end

  it "reaches everyone who can see the item, and nobody else" do
    team = new_folder(ana, "Team")
    share(team, with: budi)
    seen = cursor(budi)
    file = new_file(ana, "x", parent: team)
    new_file(ana, "private", name: "private")

    expect(changes(budi, after: seen)).to eq([ [ "upserted", file.id ] ])
    expect(changes(eko)).to eq([])
  end

  it "tells people when they lose access: unshared, or moved out" do
    team = new_folder(ana, "Team")
    file = new_file(ana, "x", parent: team)
    share(team, with: budi)
    seen = cursor(budi)
    Nodes::Update.call(user: ana, node_id: file.id, lock_version: 0, parent_id: ana.root.id)
    expect(changes(budi, after: seen)).to eq([ [ "removed", file.id ] ])

    Sharing.remove(owner: ana, node_id: team.id, handle: "budi")
    expect(changes(budi, after: seen + 1)).to eq([ [ "removed", team.id ] ])
  end

  it "numbers changes 1, 2, 3... without gaps, whatever fails or runs at once" do
    teams = [ ana, budi ].map { |user| new_folder(user, "Team") }
    share(teams[0], with: budi, role: "editor")
    share(teams[1], with: ana, role: "editor")
    # Writes in both drives, each touching both users' journals: a deadlock if
    # the user rows weren't locked in the same order.
    results = race(10) { |i| Nodes::CreateFolder.call(user: User.find([ ana, budi ][i % 2].id), parent_id: teams[(i / 2) % 2].id, name: "f#{i % 8}-#{i / 8}") }
    expect(results.grep(Exception)).to eq([])
    expect { new_folder(ana, "Team") }.to raise_error(AppError)

    [ ana, budi ].each do |user|
      expect(Change.where(user_id: user.id).order(:seq).pluck(:seq)).to eq((1..12).to_a)
      expect(cursor(user)).to eq(12)
    end
  end

  it "doesn't deadlock when many writers share the same readers" do
    ids = [ ana, budi, eko ].map(&:id)
    results = race(8) { |i| 15.times { Node.transaction { Journal.record(i, ids) } } }
    expect(results.grep(Exception)).to eq([])
    expect(Change.group(:user_id).maximum(:seq).values).to eq([ 120, 120, 120 ])
  end

  # Why the number comes from a locked row and not from a sequence.
  it "never lets a later number become visible first" do
    ana
    locked = Queue.new
    finish = Queue.new
    slow = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Node.transaction do
          Journal.record(1, [ ana.id ])
          locked << true
          finish.pop
        end
      end
    end
    locked.pop(timeout: 5) or raise "the first writer never got its lock"
    fast = Thread.new { ActiveRecord::Base.connection_pool.with_connection { Node.transaction { Journal.record(2, [ ana.id ]) } } }

    expect(fast.join(0.3)).to be_nil # waits for number 1 to commit
    expect(changes(ana)).to eq([])
    finish << true
    [ slow, fast ].each(&:join)
    expect(Change.order(:seq).pluck(:seq, :node_id)).to eq([ [ 1, 1 ], [ 2, 2 ] ])
  end
end
