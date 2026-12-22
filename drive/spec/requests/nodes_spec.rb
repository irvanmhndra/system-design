require "rails_helper"

RSpec.describe "Files and folders" do
  let!(:docs) { new_folder(ana, "Docs") }

  def patch_node(user, node, **params)
    api_patch "/v1/nodes/#{node.id}", user, params: { lock_version: node.reload.lock_version, **params }
  end

  it "shows who I am and where my drive starts" do
    api_get "/v1/me", ana
    expect(json).to include("handle" => "ana", "root_id" => ana.root.id, "changes_cursor" => 1)
  end

  it "creates folders and lists them by name, page by page" do
    %w[banana Apple cherry].each { |name| api_post "/v1/folders", ana, params: { parent_id: docs.id, name: } }
    expect(response).to have_http_status(:created)

    api_get "/v1/nodes/#{docs.id}/children", ana, params: { limit: 2 }
    expect(json["nodes"].pluck("name")).to eq(%w[Apple banana])
    api_get "/v1/nodes/#{docs.id}/children", ana, params: { limit: 2, after: json["next_after"] }
    expect(json["nodes"].pluck("name")).to eq(%w[cherry])
    expect(json["next_after"]).to be_nil
  end

  it "keeps names unique in a folder" do
    api_post "/v1/folders", ana, params: { name: "docs" }
    expect([ response.status, error_code ]).to eq([ 409, "name_taken" ])
  end

  it "renames, and refuses a rename based on old data" do
    patch_node(ana, docs, name: "Papers")
    expect(json).to include("name" => "Papers", "lock_version" => 1)

    api_patch "/v1/nodes/#{docs.id}", ana, params: { name: "Other", lock_version: 0 }
    expect([ response.status, error_code ]).to eq([ 409, "stale_node" ])
    api_patch "/v1/nodes/#{docs.id}", ana, params: { name: "Other" }
    expect([ response.status, error_code ]).to eq([ 422, "lock_version_required" ])
  end

  it "moves a folder with everything in it by changing one row" do
    file = new_file(ana, "x", parent: docs)
    target = new_folder(ana, "Archive")
    before = Node.pluck(:id, :updated_at).to_h
    patch_node(ana, docs, parent_id: target.id)
    expect(json["parent_id"]).to eq(target.id)
    expect(Node.pluck(:id, :updated_at).to_h.reject { |id, at| before[id] == at }.keys).to eq([ docs.id ])
    expect(download(ana, file.id)).to eq("x")
  end

  it "can't move a folder into itself or below itself" do
    child = new_folder(ana, "Child", parent: docs)
    [ docs, child ].each do |target|
      patch_node(ana, docs, parent_id: target.id)
      expect([ response.status, error_code ]).to eq([ 422, "move_into_itself" ])
    end
  end

  it "never makes a loop when two folders are moved into each other at once" do
    5.times do |i|
      a = new_folder(ana, "a#{i}")
      b = new_folder(ana, "b#{i}")
      moves = [ [ a, b ], [ b, a ] ]
      results = race(2) do |n|
        node, into = moves[n]
        Nodes::Update.call(user: User.find(ana.id), node_id: node.id, lock_version: 0, parent_id: into.id)
      end
      expect(results.grep(AppError).map(&:code)).to eq([ "move_into_itself" ])
    end
  end

  it "leaves the top folder alone" do
    patch_node(ana, ana.root, name: "x")
    expect(error_code).to eq("root_folder")
    api_delete "/v1/nodes/root", ana
    expect(error_code).to eq("root_folder")
  end

  describe "trash" do
    let!(:file) { new_file(ana, "x", parent: docs) }

    before { api_delete "/v1/nodes/#{docs.id}", ana }

    it "hides the folder and everything in it" do
      expect(response).to have_http_status(:no_content)
      [ docs, file ].each do |node|
        api_get "/v1/nodes/#{node.id}", ana
        expect(response).to have_http_status(:not_found)
      end
      api_get "/v1/trash", ana
      expect(json["nodes"].pluck("id")).to eq([ docs.id ])
    end

    it "restores it with its contents" do
      api_post "/v1/nodes/#{docs.id}/restore", ana
      expect(json).to include("id" => docs.id, "trashed_at" => nil)
      expect(download(ana, file.id)).to eq("x")
    end

    it "won't restore over an item that took its name" do
      new_folder(ana, "Docs")
      api_post "/v1/nodes/#{docs.id}/restore", ana
      expect([ response.status, error_code ]).to eq([ 409, "name_taken" ])
    end

    it "restores to the top folder when the old place is in the trash" do
      api_post "/v1/nodes/#{docs.id}/restore", ana
      api_delete "/v1/nodes/#{file.id}", ana
      api_delete "/v1/nodes/#{docs.id}", ana
      api_post "/v1/nodes/#{file.id}/restore", ana
      expect(json["parent_id"]).to eq(ana.root.id)
    end
  end

  describe "versions" do
    let!(:file) { new_file(ana, "first") }

    before { upload(ana, "second", node_id: file.id, base_version: 1) }

    it "keeps old versions readable" do
      api_get "/v1/nodes/#{file.id}/versions", ana
      expect(json["versions"].pluck("number")).to eq([ 2, 1 ])
      expect(download(ana, file.id, version: 1)).to eq("first")
      api_get "/v1/nodes/#{file.id}/content", ana, params: { version: 9 }
      expect(response).to have_http_status(:not_found)
    end

    it "doesn't mistake Rails' wrapped params for ?version=" do
      get "/v1/nodes/#{file.id}/content", headers: auth(ana).merge("Content-Type" => "application/json")
      expect(json["version"]).to eq(2)
    end

    it "restores an old version as a new one, without new chunks" do
      expect { api_post "/v1/nodes/#{file.id}/versions/1/restore", ana }.not_to change(Chunk, :count)
      expect(json["version"]).to eq(3)
      expect(download(ana, file.id)).to eq("first")
    end

    it "has none for folders" do
      api_get "/v1/nodes/#{docs.id}/content", ana
      expect([ response.status, error_code ]).to eq([ 422, "not_a_file" ])
    end
  end
end
