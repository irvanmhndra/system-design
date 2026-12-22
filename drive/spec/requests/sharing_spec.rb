require "rails_helper"

RSpec.describe "Sharing" do
  let!(:team) { new_folder(ana, "Team") }
  let!(:sub) { new_folder(ana, "2026", parent: team) }
  let!(:file) { new_file(ana, "plan", parent: sub) }

  before { budi }

  it "refuses requests without a valid token" do
    get "/v1/me"
    expect(response).to have_http_status(:unauthorized)
    get "/v1/me", headers: { "Authorization" => "Bearer #{token_for(ana, exp: 1.minute.ago)}" }
    expect(response).to have_http_status(:unauthorized)
  end

  it "makes someone else's files look like they don't exist" do
    { get: [ "", "/children", "/content", "/versions", "/shares" ], delete: [ "" ], post: [ "/restore", "/versions/1/restore" ] }.each do |verb, paths|
      paths.each do |path|
        public_send(verb, "/v1/nodes/#{file.id}#{path}", headers: auth(budi))
        expect(response).to have_http_status(:not_found), "#{verb} #{path}"
      end
    end
    api_patch "/v1/nodes/#{file.id}", budi, params: { name: "x", lock_version: 0 }
    expect(response).to have_http_status(:not_found)
    api_post "/v1/folders", budi, params: { parent_id: team.id, name: "x" }
    expect(response).to have_http_status(:not_found)
    start_upload(budi, "x", node_id: file.id, base_version: 1)
    expect(response).to have_http_status(:not_found)
    api_put "/v1/nodes/#{file.id}/shares/budi", budi, params: { role: "editor" }
    expect(response).to have_http_status(:not_found)
    api_patch "/v1/nodes/#{budi.root.id}", budi, params: { parent_id: { a: 1 }, lock_version: 0 }
    expect(response.status).to be < 500
  end

  it "shares a folder with everything below it, by writing one row" do
    api_put "/v1/nodes/#{team.id}/shares/budi", ana, params: { role: "viewer" }
    expect(json).to include("role" => "viewer")
    expect(download(budi, file.id)).to eq("plan")

    api_get "/v1/shared", budi
    expect(json["nodes"]).to contain_exactly(include("id" => team.id, "role" => "viewer", "parent_id" => nil))
    api_get "/v1/nodes/#{ana.root.id}", budi
    expect(response).to have_http_status(:not_found)
    api_get "/v1/nodes/#{team.id}/shares", ana
    expect(json["shares"].size).to eq(1)
  end

  it "lets viewers look and editors change" do
    share(team, with: budi)
    api_post "/v1/folders", budi, params: { parent_id: sub.id, name: "x" }
    expect([ response.status, error_code ]).to eq([ 403, "forbidden" ])

    share(sub, with: budi, role: "editor") # the stronger role on the way up wins
    api_post "/v1/folders", budi, params: { parent_id: sub.id, name: "x" }
    expect(response).to have_http_status(:created)
    expect(Node.find(json["id"]).owner).to eq(ana)

    api_put "/v1/nodes/#{sub.id}/shares/eko", budi, params: { role: "viewer" }
    expect(response).to have_http_status(:forbidden)
  end

  it "doesn't let an editor take the shared item itself away" do
    share(team, with: budi, role: "editor")
    api_delete "/v1/nodes/#{team.id}", budi
    expect(response).to have_http_status(:forbidden)
    api_patch "/v1/nodes/#{team.id}", budi, params: { parent_id: sub.id, lock_version: 0 }
    expect(response).to have_http_status(:forbidden)
    api_delete "/v1/nodes/#{file.id}", budi
    expect(response).to have_http_status(:no_content)
  end

  it "doesn't move things between two people's drives" do
    share(team, with: budi, role: "editor")
    api_patch "/v1/nodes/#{file.id}", budi, params: { parent_id: budi.root.id, lock_version: 0 }
    expect([ response.status, error_code ]).to eq([ 422, "cross_drive_move" ])
  end

  it "stops at once when the share is removed, even mid-upload" do
    share(team, with: budi, role: "editor")
    start_upload(budi, "new plan", node_id: file.id, base_version: 1)
    send_missing([ "new plan" ])
    api_delete "/v1/nodes/#{team.id}/shares/budi", ana
    expect(response).to have_http_status(:no_content)

    api_post "/v1/uploads/#{@upload_id}/complete", budi
    expect(response).to have_http_status(:not_found)
    expect(file.reload.version).to eq(1)
  end

  it "returns 409 instead of a conflicted copy when there's nowhere to put it" do
    share(file, with: budi, role: "editor") # the file only, not its folder
    upload(ana, "v2", node_id: file.id, base_version: 1)
    upload(budi, "mine", node_id: file.id, base_version: 1, on_conflict: "copy")
    expect([ response.status, error_code ]).to eq([ 409, "version_conflict" ])
  end

  it "rejects invalid shares" do
    api_put "/v1/nodes/#{team.id}/shares/budi", ana, params: { role: "god" }
    expect(error_code).to eq("invalid")
    api_put "/v1/nodes/#{team.id}/shares/ana", ana, params: { role: "viewer" }
    expect(error_code).to eq("own_item")
    api_put "/v1/nodes/root/shares/budi", ana, params: { role: "viewer" }
    expect(error_code).to eq("root_folder")
  end
end
