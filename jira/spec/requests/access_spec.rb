require "rails_helper"

RSpec.describe "Authentication and access" do
  describe "tokens" do
    it "refuses a missing, expired, forged or wrong-issuer token" do
      eng
      get "/v1/me"
      expect(response).to have_http_status(:unauthorized)

      [ token_for(ana, exp: 1.minute.ago), token_for(ana, secret: "x" * 32), token_for(ana, iss: "someone-else"), "garbage" ].each do |token|
        get "/v1/me", headers: { "Authorization" => "Bearer #{token}" }
        expect(response).to have_http_status(:unauthorized)
        expect(error_code).to eq("unauthorized")
      end
    end

    it "accepts a valid one" do
      api_get "/v1/me", ana
      expect(json).to include("handle" => "ana", "organization" => "Acme")
    end
  end

  describe "tenant isolation" do
    let!(:their_issue) { new_issue(sec, eko) }
    let!(:our_issue) { new_issue }

    it "makes another organization's project and issues look like they don't exist" do
      api_get "/v1/projects/SEC", ana
      expect(response).to have_http_status(:not_found)

      paths = [ "/v1/issues/#{their_issue.key}", "/v1/issues/#{their_issue.key}/history", "/v1/issues/#{their_issue.key}/comments",
                "/v1/issues/#{their_issue.key}/transitions", "/v1/projects/SEC/board", "/v1/projects/SEC/backlog", "/v1/projects/SEC/sprints", "/v1/projects/SEC/members" ]
      paths.each do |path|
        api_get path, ana
        expect(response).to have_http_status(:not_found), path
      end
    end

    it "can't write to another organization" do
      api_post "/v1/projects/SEC/issues", ana, params: { title: "Injected" }
      expect(response).to have_http_status(:not_found)
      api_post "/v1/issues/#{their_issue.key}/comments", ana, params: { body: "hello" }
      expect(response).to have_http_status(:not_found)
      api_patch "/v1/issues/#{their_issue.key}", ana, params: { version: 0, title: "Hacked" }
      expect(response).to have_http_status(:not_found)
      expect(their_issue.reload.title).to eq("An issue")
    end

    it "lets two organizations use the same project key" do
      theirs = Projects::Create.call(creator: eko, key: "ENG", name: "Their engineering")
      theirs_issue = new_issue(theirs, eko, title: "Theirs")

      api_get "/v1/issues/ENG-1", eko
      expect(json["id"]).to eq(theirs_issue.id)
      api_get "/v1/issues/ENG-1", ana
      expect(json["id"]).to eq(our_issue.id)
    end

    it "refuses an assignee from another organization" do
      api_post "/v1/projects/ENG/issues", ana, params: { title: "x", assignee: eko.handle }
      expect(error_code).to eq("invalid_assignee")
      api_patch "/v1/issues/#{our_issue.key}", ana, params: { version: 0, assignee: eko.handle }
      expect(error_code).to eq("invalid_assignee")
    end

    it "can't add a user from another organization as a member" do
      api_post "/v1/projects/ENG/members", ana, params: { handle: eko.handle }
      expect(error_code).to eq("invalid_member")
    end

    it "can't read another user's notification" do
      Issues::AddComment.call(issue: their_issue, author: globex.users.create!(handle: "fay", name: "Fay"), body: "hi")
      run_jobs
      notification = Notification.find_by!(user: eko)
      api_post "/v1/notifications/#{notification.id}/read", ana
      expect(response).to have_http_status(:not_found)
    end

    it "has the database refuse cross-project references even if the code doesn't" do
      other = Projects::Create.call(creator: ana, key: "OPS", name: "Ops")
      expect { our_issue.update_columns(status_id: other.statuses.first.id) }.to raise_error(ActiveRecord::InvalidForeignKey)
      expect { our_issue.update_columns(sprint_id: other.sprints.create!(name: "S").id) }.to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end

  describe "roles" do
    let!(:issue) { new_issue }

    it "hides a project from someone in the organization who isn't a member" do
      api_get "/v1/projects/ENG", outsider
      expect(response).to have_http_status(:not_found)
      api_get "/v1/issues/#{issue.key}", outsider
      expect(response).to have_http_status(:not_found)
    end

    it "lets a viewer read but not write" do
      api_get "/v1/issues/#{issue.key}", viewer
      expect(response).to have_http_status(:ok)

      [ [ "/v1/projects/ENG/issues", { title: "x" } ], [ "/v1/issues/#{issue.key}/comments", { body: "x" } ],
        [ "/v1/issues/#{issue.key}/transitions", { to: "In Progress" } ], [ "/v1/projects/ENG/sprints", { name: "x" } ] ].each do |path, params|
        api_post path, viewer, params: params
        expect(response).to have_http_status(:forbidden), path
      end
    end

    it "lets only an admin manage members" do
      api_post "/v1/projects/ENG/members", budi, params: { handle: outsider.handle }
      expect(response).to have_http_status(:forbidden)

      api_post "/v1/projects/ENG/members", ana, params: { handle: outsider.handle, role: "viewer" }
      expect(response).to have_http_status(:created)
      expect(json).to include("handle" => "omar", "role" => "viewer")

      api_post "/v1/projects/ENG/members", ana, params: { handle: outsider.handle, role: "member" }
      expect(json["role"]).to eq("member")
      api_get "/v1/projects/ENG/members", ana
      expect(json["members"].count { _1["handle"] == "omar" }).to eq(1)
    end
  end

  describe "projects" do
    it "creates a project with the default workflow and lists it for its creator" do
      api_post "/v1/projects", ana, params: { key: "web", name: "Website" }
      expect(response).to have_http_status(:created)
      expect(json["key"]).to eq("WEB")

      api_get "/v1/projects/web", ana
      expect(json["workflow"].map { _1["name"] }).to eq([ "To Do", "In Progress", "In Review", "Done" ])
      expect(json["workflow"].first["transitions_to"]).to eq([ "In Progress" ])
      api_get "/v1/projects", ana
      expect(json["projects"].map { _1["key"] }).to eq([ "WEB" ])
    end

    it "validates and de-duplicates keys" do
      eng
      api_post "/v1/projects", ana, params: { key: "ENG", name: "Again" }
      expect(response).to have_http_status(:unprocessable_content)

      api_post "/v1/projects", ana, params: { key: "not valid!", name: "x" }
      expect(response).to have_http_status(:unprocessable_content)
    end
  end
end
