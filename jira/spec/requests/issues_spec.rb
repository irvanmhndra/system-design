require "rails_helper"

RSpec.describe "Issues" do
  before { eng }

  it "creates ENG-1, ENG-2, ... in order, at the bottom of the backlog" do
    api_post "/v1/projects/ENG/issues", ana, params: { title: "First", priority: "high", story_points: 3 }
    expect(response).to have_http_status(:created)
    expect(json).to include("key" => "ENG-1", "priority" => "high", "story_points" => 3, "version" => 0)
    expect(json.dig("status", "name")).to eq("To Do")

    api_post "/v1/projects/ENG/issues", ana, params: { title: "Second" }
    expect(json["key"]).to eq("ENG-2")
    expect(eng.issues.order(:rank).pluck(:number)).to eq([ 1, 2 ])
  end

  it "gives concurrent creates different numbers and ranks, with no gaps" do
    eng
    ana
    results = race(8) { |i| Issues::Create.call(project: Project.find(eng.id), actor: User.find(ana.id), title: "Issue #{i}") }

    expect(results).to all(be_a(Issue))
    expect(results.map(&:number)).to match_array(1..8)
    expect(results.map(&:rank).uniq.size).to eq(8)
  end

  it "doesn't use up a number when the create fails" do
    expect { Issues::Create.call(project: eng, actor: ana, title: "") }.to raise_error(ActiveRecord::RecordInvalid)
    expect(new_issue.number).to eq(1)
  end

  it "needs a title and valid values" do
    api_post "/v1/projects/ENG/issues", ana, params: { description: "no title" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(error_code).to eq("invalid_body")

    api_post "/v1/projects/ENG/issues", ana, params: { title: "x", priority: "urgent" }
    expect(error_code).to eq("invalid")
    expect(json.dig("error", "message")).to match(/Priority/)
  end

  describe "idempotency" do
    def create_with_key(key, user = ana, **body)
      post "/v1/projects/ENG/issues", params: { title: "Fix login", **body }, as: :json,
           headers: auth(user).merge("Idempotency-Key" => key)
    end

    it "returns the same issue when a request is repeated, and creates nothing new" do
      create_with_key("k1", priority: "high")
      expect(response).to have_http_status(:created)
      first = json

      expect do
        create_with_key("k1", priority: "high") # a double click, or a retry after a timeout
      end.not_to(change { [ Issue.count, IssueEvent.count, queued_jobs ] })
      expect(response).to have_http_status(:ok)
      expect(json).to eq(first)
    end

    it "refuses the same key with a different body" do
      create_with_key("k1")
      create_with_key("k1", title: "Something else")
      expect(response).to have_http_status(:conflict)
      expect(error_code).to eq("idempotency_key_reused")
      expect(json.dig("error", "message")).to include("ENG-1")
      expect(Issue.count).to eq(1)
    end

    it "treats each user's keys separately" do
      create_with_key("k1")
      create_with_key("k1", budi)
      expect(response).to have_http_status(:created)
      expect(json["key"]).to eq("ENG-2")
      expect(json.dig("reporter", "handle")).to eq("budi")
    end

    it "creates one issue when the same request arrives several times at once, with no gap in numbers" do
      ana
      results = race(5) do
        Issues::Create.call(project: Project.find(eng.id), actor: User.find(ana.id), title: "Fix login", idempotency_key: "k1")
      end

      expect(results).to all(be_a(Issue))
      expect(results.map(&:id).uniq.size).to eq(1)
      expect(results.count(&:previously_new_record?)).to eq(1)
      expect(Issue.count).to eq(1)
      expect(new_issue.number).to eq(2) # the losers' counter bumps rolled back with them
    end

    it "still creates normally without a key" do
      2.times { api_post "/v1/projects/ENG/issues", ana, params: { title: "Same title" } }
      expect(Issue.pluck(:number)).to contain_exactly(1, 2)
    end

    it "rejects an empty or very long key" do
      [ "", "x" * 256 ].each do |key|
        create_with_key(key)
        expect(response).to have_http_status(:unprocessable_content)
        expect(error_code).to eq("invalid_idempotency_key")
      end
    end
  end

  describe "editing" do
    it "applies a change and records it in the history" do
      issue = new_issue
      api_patch "/v1/issues/#{issue.key}", ana, params: { version: 0, title: "New title", assignee: budi.handle }

      expect(response).to have_http_status(:ok)
      expect(json).to include("title" => "New title", "version" => 1)
      expect(json.dig("assignee", "handle")).to eq("budi")

      api_get "/v1/issues/#{issue.key}/history", ana
      changes = json["events"].last
      expect(changes).to include("kind" => "updated")
      expect(changes.dig("data", "changes", "title")).to eq([ "An issue", "New title" ])
    end

    it "refuses a save based on an old version, so nobody's edit is silently lost" do
      issue = new_issue
      api_patch "/v1/issues/#{issue.key}", ana, params: { version: 0, title: "Ana's title" }
      expect(response).to have_http_status(:ok)

      api_patch "/v1/issues/#{issue.key}", budi, params: { version: 0, description: "Budi read version 0" }
      expect(response).to have_http_status(:conflict)
      expect(error_code).to eq("stale_issue")
      expect(issue.reload).to have_attributes(title: "Ana's title", description: nil)
    end

    it "lets exactly one of several concurrent saves of the same version win" do
      issue = new_issue
      ana
      results = race(5) do |i|
        Issues::Update.call(issue: Issue.find(issue.id), actor: User.find(ana.id), version: 0, attrs: { "title" => "Title #{i}" })
      end
      expect(results.grep(Issue).size).to eq(1)
      expect(results.grep(AppError).map(&:code)).to eq([ "stale_issue" ] * 4)
    end

    it "records nothing when nothing changed" do
      issue = new_issue(title: "Same")
      api_patch "/v1/issues/#{issue.key}", ana, params: { version: 0, title: "Same" }
      expect(json["version"]).to eq(0)
      expect(issue.events.pluck(:kind)).to eq([ "created" ])
    end

    it "only accepts an epic in this project as a parent" do
      epic = new_issue(issue_type: "epic")
      story = new_issue(issue_type: "story")
      task = new_issue
      api_patch "/v1/issues/#{story.key}", ana, params: { version: 0, parent: epic.key }
      expect(json["parent_key"]).to eq(epic.key)

      api_patch "/v1/issues/#{task.key}", ana, params: { version: 0, parent: story.key }
      expect(error_code).to eq("invalid_parent")
    end
  end

  describe "the workflow" do
    let(:issue) { new_issue }

    it "lists where an issue can go, and allows those moves" do
      api_get "/v1/issues/#{issue.key}/transitions", ana
      expect(json["transitions"].map { _1["name"] }).to eq([ "In Progress" ])

      api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: "in progress" }
      expect(response).to have_http_status(:ok)
      expect(json.dig("status", "name")).to eq("In Progress")
    end

    it "refuses a move the workflow doesn't have" do
      api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: "Done" }
      expect(response).to have_http_status(:conflict)
      expect(error_code).to eq("transition_not_allowed")
      expect(issue.reload.status.name).to eq("To Do")
    end

    it "uses each project's own rules, because the workflow is data" do
      eng.workflow_transitions.create!(from_status: eng.statuses.first, to_status: eng.statuses.last)
      api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: "Done" }
      expect(response).to have_http_status(:ok)
    end

    it "sets resolved_at on entering Done and clears it on reopening" do
      [ "In Progress", "In Review", "Done" ].each { |to| api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: } }
      expect(json["resolved_at"]).to be_present

      api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: "In Progress" }
      expect(json["resolved_at"]).to be_nil
    end

    it "treats a repeated move as success, with one history entry" do
      2.times { api_post "/v1/issues/#{issue.key}/transitions", ana, params: { to: "In Progress" } }
      expect(response).to have_http_status(:ok)
      expect(issue.events.where(kind: "transitioned").count).to eq(1)
    end

    it "rolls the history back with the move if the move fails" do
      issue
      allow(Events).to receive(:record).and_raise(ActiveRecord::StatementInvalid, "boom")
      expect { Issues::Transition.call(issue:, actor: ana, to: "In Progress") }.to raise_error(ActiveRecord::StatementInvalid)
      expect(issue.reload.status.name).to eq("To Do")
    end
  end

  describe "ranking" do
    let!(:issues) { Array.new(4) { new_issue } }
    let(:order) { -> { eng.issues.order(:rank).pluck(:number) } }

    it "moves a card by writing only that card" do
      untouched = issues.values_at(0, 1, 2).map(&:rank)
      api_post "/v1/issues/#{issues[3].key}/rank", ana, params: { after: issues[0].key }

      expect(response).to have_http_status(:ok)
      expect(order.call).to eq([ 1, 4, 2, 3 ])
      expect(issues.first(3).map { _1.reload.rank }).to eq(untouched)
    end

    it "moves a card before another, including to the very top" do
      api_post "/v1/issues/#{issues[2].key}/rank", ana, params: { before: issues[0].key }
      expect(order.call).to eq([ 3, 1, 2, 4 ])
    end

    it "moves a card to the very bottom" do
      api_post "/v1/issues/#{issues[0].key}/rank", ana, params: { after: issues[3].key }
      expect(order.call).to eq([ 2, 3, 4, 1 ])
    end

    it "still moves the card when the object in memory is older than the row" do
      stale = Issue.find(issues[3].id)
      Issues::Update.call(issue: Issue.find(issues[3].id), actor: ana, version: 0, attrs: { "title" => "Edited by someone else" })

      Issues::MoveRank.call(issue: stale, after: issues[0].key)
      expect(order.call).to eq([ 1, 4, 2, 3 ])
    end

    it "doesn't change an issue's version, so an open edit stays valid" do
      api_post "/v1/issues/#{issues[3].key}/rank", ana, params: { after: issues[0].key }
      expect(json["version"]).to eq(0)
    end

    it "keeps every card when people drop into the same gap at once" do
      ana
      ids = issues.map(&:id)
      anchor = issues[0].key
      results = race(3) { |i| Issues::MoveRank.call(issue: Issue.find(ids[i + 1]), after: anchor) }

      expect(results).to all(be_a(Issue))
      ranks = eng.issues.pluck(:rank)
      expect(ranks.uniq.size).to eq(4)
      expect(order.call.first).to eq(1)
    end

    it "validates the target" do
      api_post "/v1/issues/#{issues[0].key}/rank", ana, params: { before: issues[1].key, after: issues[2].key }
      expect(error_code).to eq("invalid_rank_target")

      api_post "/v1/issues/#{issues[0].key}/rank", ana, params: { after: issues[0].key }
      expect(error_code).to eq("invalid_rank_target")

      api_post "/v1/issues/#{issues[0].key}/rank", ana, params: { after: "ENG-999" }
      expect(error_code).to eq("invalid_rank_target")
    end

    it "rebalances once a gap has been split too often, and the order survives" do
      # Always drop into the same shrinking gap: the worst case for rank length.
      200.times do |i|
        card = issues[(i % 2) + 2]
        Issues::MoveRank.call(issue: card.reload, after: issues[0].key)
      end
      expect(RebalanceRanksJob.jobs).not_to be_empty
      before = order.call
      expect(eng.issues.maximum("length(rank)")).to be > Rank::MAX_LENGTH

      RebalanceRanksJob.drain

      expect(order.call).to eq(before)
      expect(eng.issues.maximum("length(rank)")).to eq(Rank::WIDTH)
    end
  end

  it "doesn't let an epic with issues under it become something else" do
    epic = new_issue(issue_type: "epic")
    new_issue(parent: epic.key)
    api_patch "/v1/issues/#{epic.key}", ana, params: { version: 0, issue_type: "story" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(epic.reload.issue_type).to eq("epic")
  end

  it "refuses story points that don't fit" do
    api_post "/v1/projects/#{eng.key}/issues", ana, params: { title: "Huge", story_points: 3_000_000_000 }
    expect(response).to have_http_status(:unprocessable_content)
  end
end
