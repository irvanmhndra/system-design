require "rails_helper"

RSpec.describe "JQL search" do
  def search(jql, user = ana, **params)
    api_get "/v1/search", user, params: { jql:, **params }
    json["issues"]&.map { _1["key"] }
  end

  let!(:bug) { new_issue(title: "Login times out on mobile", issue_type: "bug", priority: "highest", assignee: budi.handle, story_points: 3) }
  let!(:story) { new_issue(title: "Persist the cart", issue_type: "story", priority: "high", description: "Guests lose their login session", assignee: ana.handle, story_points: 8) }
  let!(:task) { new_issue(title: "Upgrade Rails", priority: "low") }

  before { Issues::Transition.call(issue: story, actor: ana, to: "In Progress") }

  it "matches fields, case-insensitively" do
    expect(search("status = 'in progress'")).to eq([ story.key ])
    expect(search("type = BUG")).to eq([ bug.key ])
    expect(search("statusCategory = 'To Do' ORDER BY created ASC")).to eq([ bug.key, task.key ])
    expect(search("project in (eng) AND priority = low")).to eq([ task.key ])
  end

  it "supports currentUser() and EMPTY" do
    expect(search("assignee = currentUser()")).to eq([ story.key ])
    expect(search("assignee = currentUser()", budi)).to eq([ bug.key ])
    expect(search("assignee IS EMPTY")).to eq([ task.key ])
    expect(search("points IS NOT EMPTY ORDER BY created ASC")).to eq([ bug.key, story.key ])
  end

  it "supports comparisons" do
    expect(search("priority >= high ORDER BY priority DESC")).to eq([ bug.key, story.key ])
    expect(search("points > 3")).to eq([ story.key ])
    expect(search("created >= -1h ORDER BY created ASC")).to eq([ bug.key, story.key, task.key ])
    expect(search("created < -1h")).to eq([])
    expect(search("created = #{Date.current.iso8601} ORDER BY created ASC")).to eq([ bug.key, story.key, task.key ])
  end

  it "finds sprints by function" do
    sprint = eng.sprints.create!(name: "S1")
    Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ bug.key ])
    expect(search("sprint in openSprints()")).to eq([])
    Sprints::Start.call(sprint)
    expect(search("sprint in openSprints()")).to eq([ bug.key ])
    expect(search("sprint = #{sprint.id}")).to eq([ bug.key ])
    expect(search("sprint IS EMPTY ORDER BY created ASC")).to eq([ story.key, task.key ])
  end

  it "searches title and description, ranking stems, not exact words" do
    expect(search("text ~ login ORDER BY created ASC")).to eq([ bug.key, story.key ])
    expect(search("text ~ 'persisting carts'")).to eq([ story.key ])
    expect(search("text !~ login")).to eq([ task.key ])
  end

  it "gives AND higher precedence than OR, and respects parentheses" do
    expect(search("type = bug OR type = story AND priority = low")).to eq([ bug.key ])
    expect(search("(type = bug OR type = story) AND priority = high")).to eq([ story.key ])
  end

  it "keeps unassigned issues under NOT, despite SQL's NULL rules" do
    expect(search("NOT assignee = budi ORDER BY created ASC")).to eq([ story.key, task.key ])
  end

  it "explains a query it can't run" do
    { "status =" => /expected a value/, "status" => /expected an operator/, "(type = bug" => /closing parenthesis/,
      "secret_column = 1" => /unknown field/, "text = x" => /only supports ~/, "priority = urgent" => /unknown priority/,
      "ORDER BY password" => /can't sort by/, "status > Done" => /doesn't support/, "type = bug extra" => /expected AND, OR/,
      "created > tomorrow" => /needs a date/ }.each do |jql, message|
      search(jql)
      expect(response).to have_http_status(:unprocessable_content), jql
      expect(error_code).to eq("invalid_jql")
      expect(json.dig("error", "message")).to match(message), jql
    end
  end

  it "limits how deeply a query can nest" do
    search("#{"(" * 50}type = bug#{")" * 50}")
    expect(json.dig("error", "message")).to match(/nested too deeply/)
    search("#{"NOT " * 50}type = bug")
    expect(json.dig("error", "message")).to match(/nested too deeply/)
  end

  it "treats SQL in a value as plain text" do
    expect(search(%q{status = "x') OR 1=1 --"})).to eq([])
    expect(search(%q(text ~ "'; DROP TABLE issues; --"))).to eq([])
    expect(Issue.count).to eq(3)
  end

  describe "tenant isolation" do
    let!(:secret) { new_issue(sec, eko, title: "Login secrets") }

    it "never returns another organization's issues, however the query is written" do
      [ "", "text ~ login", "project = SEC", "project = SEC OR project = ENG",
        "type = task OR type != task", "NOT type = nothing", "assignee IS EMPTY OR assignee IS NOT EMPTY" ].each do |jql|
        expect(search(jql)).not_to include(secret.key), jql
      end
    end

    it "doesn't return a project in the same organization you aren't a member of" do
      private_project = Projects::Create.call(creator: budi, key: "HR", name: "HR")
      hidden = new_issue(private_project, budi, title: "Salaries")
      expect(search("text ~ salaries", ana)).to eq([])
      expect(search("text ~ salaries", budi)).to eq([ hidden.key ])
    end
  end

  describe "pagination" do
    it "walks every issue once, for each sort order" do
      5.times { new_issue(priority: "medium") }
      all = eng.issues.pluck(:number).size

      [ "ORDER BY created DESC", "ORDER BY created ASC", "ORDER BY updated DESC", "ORDER BY priority DESC", "ORDER BY priority ASC", "ORDER BY rank", "ORDER BY rank DESC" ].each do |order|
        seen = []
        cursor = nil
        loop do
          seen.concat(search(order, ana, limit: 2, cursor:))
          cursor = json["next_cursor"] or break
        end
        expect(seen.size).to eq(all), order
        expect(seen.uniq.size).to eq(all), order
      end
    end

    it "isn't disturbed by new issues arriving between pages, unlike OFFSET" do
      5.times { new_issue }
      first_page = search("ORDER BY created DESC", ana, limit: 3)
      cursor = json["next_cursor"]
      new_issue # would shift every later row by one under OFFSET

      second_page = search("ORDER BY created DESC", ana, limit: 3, cursor:)
      expect(first_page & second_page).to eq([])
    end

    it "rejects a garbage cursor, or one from a different sort" do
      search("", ana, cursor: "not-a-cursor")
      expect(error_code).to eq("invalid_cursor")

      search("ORDER BY rank", ana, limit: 1)
      search("ORDER BY created", ana, cursor: json["next_cursor"])
      expect(error_code).to eq("invalid_cursor")
    end
  end
end
