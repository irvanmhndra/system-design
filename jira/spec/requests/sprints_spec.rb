require "rails_helper"

RSpec.describe "Sprints and boards" do
  let(:sprint) { eng.sprints.create!(name: "Sprint 1") }

  def done!(issue)
    [ "In Progress", "In Review", "Done" ].each { |to| Issues::Transition.call(issue: issue.reload, actor: ana, to:) }
  end

  it "plans issues into a sprint and back to the backlog" do
    issue = new_issue
    api_post "/v1/projects/ENG/sprints/#{sprint.id}/issues", ana, params: { issue_keys: [ issue.key ] }
    expect(response).to have_http_status(:ok)
    expect(issue.reload.sprint).to eq(sprint)

    api_get "/v1/projects/ENG/backlog", ana
    expect(json["issues"]).to eq([])

    api_post "/v1/projects/ENG/backlog", ana, params: { issue_keys: [ issue.key ] }
    expect(issue.reload.sprint).to be_nil
    expect(issue.events.where(kind: "sprint_changed").count).to eq(2)
  end

  it "pages the backlog in rank order, without finished issues" do
    issues = Array.new(3) { new_issue }
    finished = new_issue
    done!(finished)

    api_get "/v1/projects/ENG/backlog", ana, params: { limit: 2 }
    expect(json["issues"].map { _1["key"] }).to eq(issues.first(2).map(&:key))

    api_get "/v1/projects/ENG/backlog", ana, params: { limit: 2, after_rank: json["next_after_rank"] }
    expect(json["issues"].map { _1["key"] }).to eq([ issues.last.key ])
    expect(json["next_after_rank"]).to be_nil
  end

  it "refuses issues when the sprint was closed a moment ago" do
    seen = Sprint.find(sprint.id) # loaded by a request that is a bit slower
    Sprints::Start.call(sprint)
    Sprints::Complete.call(sprint:, actor: ana)
    expect { Sprints::AssignIssues.call(project: eng, actor: ana, sprint: seen, keys: [ new_issue.key ]) }
      .to raise_error(AppError, /closed sprint/)
  end

  it "refuses a sprint id from another project" do
    other = Projects::Create.call(creator: ana, key: "OPS", name: "Ops").sprints.create!(name: "Theirs")
    api_post "/v1/projects/ENG/sprints/#{other.id}/start", ana
    expect(response).to have_http_status(:not_found)
  end

  it "refuses an issue from another project" do
    other = new_issue(Projects::Create.call(creator: ana, key: "OPS", name: "Ops"))
    api_post "/v1/projects/ENG/sprints/#{sprint.id}/issues", ana, params: { issue_keys: [ other.key ] }
    expect(error_code).to eq("invalid_issue_keys")
  end

  describe "starting" do
    it "snapshots the committed points" do
      Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ new_issue(story_points: 3).key, new_issue(story_points: 5).key, new_issue.key ])
      api_post "/v1/projects/ENG/sprints/#{sprint.id}/start", ana
      expect(json).to include("state" => "active", "committed_points" => 8)
    end

    it "allows one active sprint per project, even when two start at once" do
      sprints = [ sprint, eng.sprints.create!(name: "Sprint 2") ]
      results = race(2) { |i| Sprints::Start.call(Sprint.find(sprints[i].id)) }

      expect(results.grep(Sprint).size).to eq(1)
      expect(results.grep(AppError).map(&:code)).to eq([ "sprint_already_active" ])
      expect(eng.sprints.where(state: "active").count).to eq(1)
    end

    it "can't restart a sprint" do
      Sprints::Start.call(sprint)
      api_post "/v1/projects/ENG/sprints/#{sprint.id}/start", ana
      expect(error_code).to eq("invalid_sprint_state")
    end
  end

  describe "completing" do
    let(:finished) { new_issue(story_points: 3) }
    let(:unfinished) { new_issue(story_points: 5) }
    let(:next_sprint) { eng.sprints.create!(name: "Sprint 2") }

    before do
      Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ finished.key, unfinished.key ])
      Sprints::Start.call(sprint)
      done!(finished)
    end

    it "moves unfinished issues to the backlog and records velocity" do
      api_post "/v1/projects/ENG/sprints/#{sprint.id}/complete", ana
      expect(response).to have_http_status(:ok)
      expect(json).to include("state" => "closed", "committed_points" => 8, "completed_points" => 3)
      expect(unfinished.reload.sprint_id).to be_nil
      expect(finished.reload.sprint_id).to eq(sprint.id)
    end

    it "bumps the version of moved issues, so stale edits are caught" do
      expect { Sprints::Complete.call(sprint:, actor: ana) }.to change { unfinished.reload.lock_version }.by(1)
      expect(unfinished.events.where(kind: "sprint_changed").count).to eq(2) # planned in, moved out
    end

    it "can move them to a chosen future sprint" do
      api_post "/v1/projects/ENG/sprints/#{sprint.id}/complete", ana, params: { move_to_sprint_id: next_sprint.id }
      expect(unfinished.reload.sprint_id).to eq(next_sprint.id)
    end

    it "can't move them to a sprint in another project" do
      other = Projects::Create.call(creator: ana, key: "OPS", name: "Ops").sprints.create!(name: "Theirs")
      api_post "/v1/projects/ENG/sprints/#{sprint.id}/complete", ana, params: { move_to_sprint_id: other.id }
      expect(response).to have_http_status(:not_found)
      expect(sprint.reload.state).to eq("active")
    end

    it "only completes the active sprint" do
      api_post "/v1/projects/ENG/sprints/#{next_sprint.id}/complete", ana
      expect(error_code).to eq("invalid_sprint_state")
    end
  end

  describe "the board" do
    it "has one column per status, with cards in rank order" do
      first = new_issue
      second = new_issue
      moving = new_issue
      Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ first.key, second.key, moving.key ])
      Sprints::Start.call(sprint)
      Issues::MoveRank.call(issue: second, before: first.key)
      Issues::Transition.call(issue: moving, actor: ana, to: "In Progress")

      api_get "/v1/projects/ENG/board", ana
      expect(json["sprint"]["id"]).to eq(sprint.id)
      columns = json["columns"].to_h { [ _1["name"], _1["issues"].map { |issue| issue["key"] } ] }
      expect(columns).to eq("To Do" => [ second.key, first.key ], "In Progress" => [ moving.key ], "In Review" => [], "Done" => [])
    end

    it "returns empty columns, not null, when there's no active sprint" do
      eng
      api_get "/v1/projects/ENG/board", ana
      expect(json["sprint"]).to be_nil
      expect(json["columns"].map { _1["issues"] }).to all(eq([]))
    end

    def count_queries
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name].in?([ "SCHEMA", "TRANSACTION" ]) || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      count
    end

    it "costs the same number of queries however many cards it has (no N+1)" do
      keys = [ new_issue(assignee: budi.handle).key ]
      Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys:)
      Sprints::Start.call(sprint)
      few = count_queries { api_get "/v1/projects/ENG/board", ana }

      extra = Array.new(10) { new_issue(assignee: budi.handle).key }
      Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: extra)
      many = count_queries { api_get "/v1/projects/ENG/board", ana }

      expect(json["columns"].first["issues"].size).to eq(11)
      expect(many).to eq(few)
    end
  end
end
