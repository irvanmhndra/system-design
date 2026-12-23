require "rails_helper"

RSpec.describe "Comments, watchers and notifications" do
  let(:issue) { new_issue(assignee: budi.handle) }

  def notifications(user, **params)
    api_get "/v1/notifications", user, params: params
    json["notifications"]
  end

  it "notifies watchers, but not the person who acted" do
    issue
    run_jobs
    api_post "/v1/issues/#{issue.key}/comments", ana, params: { body: "Looks good" }
    expect(response).to have_http_status(:created)
    run_jobs

    kinds = notifications(budi).map { _1["kind"] }
    expect(kinds).to include("commented")
    expect(notifications(ana).map { _1["kind"] }).not_to include("commented")
  end

  it "notifies people @mentioned, and they start watching" do
    citra = acme.users.create!(handle: "citra", name: "Citra")
    eng.project_members.create!(user: citra)
    Issues::AddComment.call(issue:, author: ana, body: "@citra please check this, thanks me@example.com")
    run_jobs

    expect(notifications(citra).first).to include("issue_key" => issue.key, "kind" => "commented")
    expect(issue.watchers.pluck(:user_id)).to include(citra.id)
  end

  it "ignores a mention of someone outside the project" do
    outsider
    Issues::AddComment.call(issue:, author: ana, body: "@omar and @eko")
    run_jobs
    expect(Notification.where(user: outsider)).to be_empty
    expect(issue.watchers.pluck(:user_id)).not_to include(outsider.id)
  end

  it "doesn't notify twice when a job is retried" do
    event = Issues::AddComment.call(issue:, author: ana, body: "hi") && issue.events.last
    2.times { FanOutNotificationsJob.new.perform(event.id) }
    expect(Notification.where(issue_event: event, user: budi).count).to eq(1)
  end

  it "lets people watch and unwatch" do
    issue
    put "/v1/issues/#{issue.key}/watch", headers: auth(viewer)
    expect(response).to have_http_status(:no_content)
    put "/v1/issues/#{issue.key}/watch", headers: auth(viewer) # again: still one row
    expect(issue.watchers.where(user: viewer).count).to eq(1)

    delete "/v1/issues/#{issue.key}/watch", headers: auth(viewer)
    expect(issue.watchers.where(user: viewer)).to be_empty
  end

  it "lists and marks notifications, newest first" do
    2.times { |i| Issues::AddComment.call(issue:, author: ana, body: "comment #{i}") }
    run_jobs
    all = notifications(budi)
    expect(all.map { _1["event_id"] }).to eq(all.map { _1["event_id"] }.sort.reverse)

    2.times { api_post "/v1/notifications/#{all.first["id"]}/read", budi }
    expect(response).to have_http_status(:ok)
    expect(json["read"]).to be(true)
    expect(notifications(budi, unread: "true").map { _1["id"] }).not_to include(all.first["id"])

    expect(notifications(budi, before_event_id: all.first["event_id"]).map { _1["id"] }).to eq(all.drop(1).map { _1["id"] })
  end

  it "sorts by when things happened, even if the jobs finished out of order" do
    older = Issues::AddComment.call(issue:, author: ana, body: "older") && issue.events.last
    newer = Issues::AddComment.call(issue:, author: ana, body: "newer") && issue.events.last
    FanOutNotificationsJob.new.perform(newer.id)
    FanOutNotificationsJob.new.perform(older.id)

    expect(notifications(budi).map { _1["event_id"] }).to eq([ newer.id, older.id ])
  end

  it "pages comments in order" do
    3.times { |i| Issues::AddComment.call(issue:, author: ana, body: "comment #{i}") }
    api_get "/v1/issues/#{issue.key}/comments", viewer, params: { limit: 2 }
    expect(json["comments"].map { _1["body"] }).to eq([ "comment 0", "comment 1" ])

    api_get "/v1/issues/#{issue.key}/comments", viewer, params: { after_id: json["comments"].last["id"] }
    expect(json["comments"].map { _1["body"] }).to eq([ "comment 2" ])
  end
end

# The outbox: issue_events rows commit with the change, and OutboxRelayJob
# pushes them to Sidekiq afterwards.
RSpec.describe "Outbox relay", type: :model do
  let(:issue) { new_issue(assignee: budi.handle) }

  def unpublished = IssueEvent.where(published_at: nil)
  def pushed_fan_outs = FanOutNotificationsJob.jobs.map { _1["args"].first }

  it "commits the event with the change, and asks for a relay only after COMMIT" do
    ActiveRecord::Base.transaction do
      issue
      expect(OutboxRelayJob.jobs).to be_empty # nothing reaches Redis while the transaction is open
    end
    expect(unpublished.pluck(:kind)).to eq([ "created" ])
    expect(OutboxRelayJob.jobs.size).to eq(1)
  end

  it "leaves nothing behind when the change rolls back" do
    issue
    Sidekiq::Job.clear_all
    ActiveRecord::Base.transaction do
      Issues::AddComment.call(issue:, author: ana, body: "never saved")
      raise ActiveRecord::Rollback
    end
    expect(issue.events.where(kind: "commented")).to be_empty
    expect(OutboxRelayJob.jobs).to be_empty
  end

  it "pushes each unpublished event once and marks it published" do
    event = issue.events.last
    OutboxRelayJob.new.perform
    OutboxRelayJob.new.perform # a second run finds nothing new

    expect(pushed_fan_outs).to eq([ event.id ])
    expect(event.reload.published_at).to be_present
  end

  it "re-sends after a crash between the push and the UPDATE, and the fan-out stays idempotent" do
    Issues::AddComment.call(issue:, author: ana, body: "hello")
    event = issue.events.last

    # The push to Redis succeeds, then the process dies before COMMIT.
    allow(IssueEvent).to receive(:where).and_call_original
    allow_any_instance_of(ActiveRecord::Relation).to receive(:update_all).and_raise(RuntimeError, "process died")
    expect { OutboxRelayJob.new.perform }.to raise_error(RuntimeError)
    RSpec::Mocks.space.reset_all

    expect(event.reload.published_at).to be_nil # rolled back, so it will be sent again
    OutboxRelayJob.new.perform
    expect(pushed_fan_outs.count(event.id)).to eq(2) # at-least-once: delivered twice

    FanOutNotificationsJob.drain
    expect(Notification.where(issue_event: event, user: budi).count).to eq(1) # but only one notification
  end

  it "never pushes the same event from two relays running at once" do
    5.times { |i| Issues::AddComment.call(issue:, author: ana, body: "comment #{i}") }
    ids = unpublished.pluck(:id)

    race(3) { OutboxRelayJob.new.perform }

    expect(pushed_fan_outs).to match_array(ids)
    expect(unpublished).to be_empty
  end

  it "doesn't relay the bulk history rows written when a sprint closes" do
    sprint = eng.sprints.create!(name: "S1")
    Sprints::AssignIssues.call(project: eng, actor: ana, sprint:, keys: [ issue.key ])
    Sprints::Start.call(sprint)
    OutboxRelayJob.new.perform
    Sidekiq::Job.clear_all

    Sprints::Complete.call(sprint:, actor: ana)
    expect(issue.events.where(kind: "sprint_changed").count).to eq(2)
    expect(unpublished).to be_empty
  end

  it "says 201 when Redis is down: the issue is saved, and the cron relays the event", type: :request do
    allow(OutboxRelayJob).to receive(:perform_async).and_raise(RedisClient::CannotConnectError)
    api_post "/v1/projects/#{eng.key}/issues", ana, params: { title: "Saved" }
    expect(response).to have_http_status(:created)
    expect(unpublished.count).to eq(IssueEvent.count)
  end
end
