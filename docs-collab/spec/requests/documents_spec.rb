require "rails_helper"

RSpec.describe "Documents" do
  def change(ops, base: 0, as: ana, **options)
    api_post "/v1/documents/#{document.id}/operations", { base_revision: base, ops:, **tab, **options }, as:
  end

  it "creates, edits and reads" do
    api_post "/v1/documents", { title: "Plan" }
    expect(json).to include("title" => "Plan", "content" => "", "revision" => 0, "role" => "owner")
    @document = Document.find(json["id"])
    change([ "Ship it 🚀" ])
    expect(response).to have_http_status(:created)
    change([ 9, "!" ], base: 1)
    api_get "/v1/documents/#{document.id}"
    expect(json).to include("content" => "Ship it 🚀!", "revision" => 2)
    api_get "/v1/documents/#{document.id}/operations?since=1"
    expect(json["operations"].pluck("revision", "ops")).to eq([ [ 2, [ 9, "!" ] ] ])
    expect(json["latest_revision"]).to eq(2)
    api_get "/v1/documents"
    expect(json["documents"]).to eq([ { "id" => document.id, "title" => "Plan", "revision" => 2 } ])
  end

  it "goes back to an old version without losing the new one" do
    change([ "one" ])
    change([ 3, " two" ], base: 1)
    api_post "/v1/documents/#{document.id}/revisions/1/restore"
    expect(json).to include("revision" => 3, "ops" => [ 3, -4 ])
    api_get "/v1/documents/#{document.id}/revisions/2"
    expect(json).to eq("revision" => 2, "content" => "one two")
    api_get "/v1/documents/#{document.id}/revisions/4"
    expect(response).to have_http_status(:not_found)
  end

  it "lets viewers read, editors write, and only the owner share" do
    path = "/v1/documents/#{document.id}"
    api_get path, as: budi
    expect(response).to have_http_status(:not_found)

    api_put "#{path}/shares", { handle: budi.handle, role: "viewer" }
    expect(json["shares"]).to eq([ { "handle" => "budi", "role" => "viewer" } ])
    api_get path, as: budi
    expect(json["role"]).to eq("viewer")
    change([ "x" ], as: budi)
    expect(failure).to eq([ 403, "forbidden" ])
    api_post "#{path}/revisions/0/restore", as: budi
    expect(failure).to eq([ 403, "forbidden" ])

    api_put "#{path}/shares", { handle: "budi", role: "editor" }
    change([ "x" ], as: budi)
    expect(response).to have_http_status(:created)
    api_put "#{path}/shares", { handle: "ana", role: "editor" }, as: budi
    expect(failure).to eq([ 403, "forbidden" ])

    api_put "#{path}/shares", { handle: "budi", role: nil }
    change([ "x" ], as: budi)
    expect(response).to have_http_status(:not_found)
  end

  it "explains what's wrong" do
    [ nil, "x", [ 1.5 ], [ [] ], [ "\u0000" ], { a: 1 } ].each do |ops|
      change(ops)
      expect(failure).to eq([ 422, "invalid_operation" ])
    end
    change([ "a" ], client_id: "me")
    expect(failure).to eq([ 422, "invalid_operation" ])
    stub_const("SubmitOperation::MAX_BEHIND", -1)
    change([ "a" ])
    expect(failure).to eq([ 409, "too_far_behind" ])
    api_get "/v1/documents/#{document.id}/operations"
    expect(failure).to eq([ 422, "invalid_since" ])
    api_post "/v1/documents", { title: " " }
    expect(failure).to eq([ 422, "invalid_title" ])
    api_put "/v1/documents/#{document.id}/shares", { handle: "budi", role: "king" }
    expect(failure).to eq([ 422, "invalid_role" ])
    get "/v1/documents"
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
