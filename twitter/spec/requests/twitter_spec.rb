require "rails_helper"

RSpec.describe "Twitter" do
  def register(handle)
    post "/v1/users", params: { user: { handle:, name: handle.capitalize } }, as: :json
    { "Authorization" => "Bearer #{json.fetch("token")}", handle: }
  end

  def tweet(auth, body)
    post "/v1/tweets", params: { tweet: { body: } }, headers: auth.except(:handle), as: :json
    expect(response).to have_http_status(:created)
    json["id"]
  end

  def follow(auth, other) = post("/v1/users/#{other[:handle]}/follow", headers: auth.except(:handle))

  def timeline(auth, **query)
    get "/v1/timeline", params: query, headers: auth.except(:handle)
    json
  end

  def bodies(page) = page["tweets"].pluck("body")
  def user_id(auth) = User.find_by!(handle: auth[:handle]).id

  let!(:alice) { register("alice") }
  let!(:bob) { register("bob") }

  describe "accounts" do
    it "rejects requests without a valid token" do
      post "/v1/tweets", params: { tweet: { body: "hi" } }, headers: { "Authorization" => "Bearer nope" }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it "keeps handles unique, case-insensitively" do
      post "/v1/users", params: { user: { handle: "ALICE", name: "Fake" } }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "only stores a hash of the token" do
      expect(User.find_by!(handle: "alice").api_token_digest).not_to include(alice["Authorization"].split.last)
    end
  end

  describe "tweeting" do
    it "enforces 280 characters" do
      post "/v1/tweets", params: { tweet: { body: "x" * 281 } }, headers: alice.except(:handle), as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns the id as a string (64-bit ids break JavaScript numbers)" do
      expect(tweet(alice, "hello")).to match(/\A\d+\z/)
    end

    it "enqueues the fan-out job with the tweet" do
      expect { tweet(alice, "hello") }.to have_enqueued_job(FanOutTweetJob)
      expect(User.find_by!(handle: "alice").tweets_count).to eq(1)
    end
  end

  describe "home timeline (fan-out on write)" do
    before { follow(alice, bob) }

    it "delivers a followed user's tweet into my timeline" do
      timeline(alice) # alice is active: her timeline is materialized in Redis
      perform_enqueued_jobs { tweet(bob, "bob's first") }

      expect(RedisStore.client.lrange(HomeTimeline.key(user_id(alice)), 0, -1)).to include(Tweet.last.id.to_s)
      expect(bodies(timeline(alice))).to eq([ "bob's first" ])
    end

    it "doesn't push into timelines of inactive users, and rebuilds them on first read" do
      perform_enqueued_jobs { tweet(bob, "while you were away") }
      expect(RedisStore.client.exists?(HomeTimeline.key(user_id(alice)))).to be(false)

      expect(bodies(timeline(alice))).to eq([ "while you were away" ]) # rebuilt from Postgres
      expect(RedisStore.client.exists?(HomeTimeline.key(user_id(alice)))).to be(true)
    end

    it "includes my own tweets and orders everything newest first" do
      timeline(alice)
      perform_enqueued_jobs do
        tweet(bob, "1")
        tweet(alice, "2")
        tweet(bob, "3")
      end
      expect(bodies(timeline(alice))).to eq(%w[3 2 1])
    end

    it "shows a newly followed user's older tweets (follow invalidates the cache)" do
      carol = register("carol")
      perform_enqueued_jobs { tweet(carol, "carol from before") }
      timeline(alice)

      follow(alice, carol)
      expect(bodies(timeline(alice))).to include("carol from before")

      delete "/v1/users/carol/follow", headers: alice.except(:handle)
      expect(bodies(timeline(alice))).not_to include("carol from before")
    end

    it "pages with a cursor and never repeats or skips a tweet" do
      perform_enqueued_jobs { 7.times { |i| tweet(bob, "t#{i}") } }
      first = timeline(alice, limit: 3)
      second = timeline(alice, limit: 3, before: first["next_cursor"])
      third = timeline(alice, limit: 3, before: second["next_cursor"])

      expect(bodies(first) + bodies(second) + bodies(third)).to eq(%w[t6 t5 t4 t3 t2 t1 t0])
      expect(third["next_cursor"]).to be_nil
    end

    it "drops deleted tweets lazily at read time" do
      timeline(alice)
      perform_enqueued_jobs { tweet(bob, "oops") }
      delete "/v1/tweets/#{Tweet.last.id}", headers: bob.except(:handle)
      expect(response).to have_http_status(:no_content)

      expect(RedisStore.client.llen(HomeTimeline.key(user_id(alice)))).to be > 1 # id still cached...
      expect(bodies(timeline(alice))).to be_empty # ...but not shown
    end

    # Runs the block at the worst moment: the rebuild has read Postgres, but the list isn't in Redis yet.
    def during_rebuild
      calls = 0
      allow(RedisStore.client).to receive(:multi).and_wrap_original do |original, &block|
        yield if (calls += 1) == 1
        original.call(&block)
      end
    end

    it "keeps a tweet that is posted while the timeline is being rebuilt" do
      during_rebuild do
        FanOutTweetJob.perform_now(User.find_by!(handle: "bob").tweets.create!(body: "just now").id)
      end
      timeline(alice)
      expect(bodies(timeline(alice))).to eq([ "just now" ])
    end

    it "sees a follow that happens while the timeline is being rebuilt" do
      carol = register("carol")
      tweet(carol, "from carol")
      during_rebuild { Follows.follow(User.find_by!(handle: "alice"), User.find_by!(handle: "carol")) }
      timeline(alice)
      expect(bodies(timeline(alice))).to eq([ "from carol" ])
    end

    it "de-duplicates when a retried job pushes the same tweet twice" do
      timeline(alice)
      tweet(bob, "once")
      2.times { FanOutTweetJob.perform_now(Tweet.last.id) }
      expect(bodies(timeline(alice))).to eq([ "once" ])
    end
  end

  describe "celebrities (fan-out on read)" do
    before { stub_const("User::CELEBRITY_THRESHOLD", 2) }

    it "skips pushing a celebrity's tweet, and merges it in at read time" do
      carol = register("carol")
      follow(alice, bob)
      follow(carol, bob) # bob now has 2 followers = celebrity
      timeline(alice)

      perform_enqueued_jobs do
        tweet(alice, "mine")
        tweet(bob, "celebrity tweet")
      end
      expect(RedisStore.client.lrange(HomeTimeline.key(user_id(alice)), 0, -1)).not_to include(Tweet.last.id.to_s)
      expect(bodies(timeline(alice))).to eq([ "celebrity tweet", "mine" ])
    end
  end

  describe "follows & likes" do
    it "is idempotent and keeps counters right" do
      2.times { follow(alice, bob) }
      get "/v1/users/bob"
      expect(json).to include("followers_count" => 1)

      id = tweet(bob, "like me")
      2.times { post "/v1/tweets/#{id}/like", headers: alice.except(:handle) }
      expect(json).to include("likes_count" => 1, "liked" => true)

      delete "/v1/tweets/#{id}/like", headers: alice.except(:handle)
      delete "/v1/tweets/#{id}/like", headers: alice.except(:handle)
      expect(json).to include("likes_count" => 0, "liked" => false)
    end

    it "refuses to follow yourself" do
      follow(alice, alice)
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "marks which tweets I liked without an N+1" do
      ids = Array.new(3) { |i| tweet(bob, "t#{i}") }
      post "/v1/tweets/#{ids[1]}/like", headers: alice.except(:handle)

      count_queries = lambda do
        n = 0
        counter = ->(*, payload) { n += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          get "/v1/users/bob/tweets", headers: alice.except(:handle)
        end
        n
      end

      with_three = count_queries.call
      expect(json["tweets"].map { it["liked"] }).to eq([ false, true, false ])

      5.times { |i| tweet(bob, "more #{i}") }
      expect(count_queries.call).to eq(with_three) # 8 tweets, same number of queries
    end
  end
end
