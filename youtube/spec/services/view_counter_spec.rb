require "rails_helper"

RSpec.describe ViewCounter do
  def bare_video
    owner = user
    upload = owner.uploads.create!(filename: "x", size: 1, sha256: "0" * 64, expires_at: 1.day.from_now, state: "complete")
    Video.create!(user: owner, upload:, title: "x", visibility: "public", state: "ready")
  end

  def redis = Media.redis

  it "applies a batch whose flusher crashed before Postgres" do
    video = bare_video
    3.times { ViewCounter.record(video, SecureRandom.uuid) }
    # Renamed to a flushing key, then the process died.
    ViewCounter::CLAIM.call([ ViewCounter.key("pending", video.id), ViewCounter.key("flushing", video.id, SecureRandom.uuid) ], [])
    redis.call("SREM", ViewCounter.dirty, video.id.to_s)
    ViewCounter.flush
    expect(video.reload.view_count).to eq(3)
    expect(redis.call("KEYS", ViewCounter.key("*", "*"))).to all(start_with(ViewCounter.key("seen")))
  end

  it "doesn't count a batch twice when the flusher crashed after Postgres" do
    video = bare_video
    batch = SecureRandom.uuid
    redis.call("SET", ViewCounter.key("flushing", video.id, batch), 5)
    ViewCounter.apply(video.id, batch, 5)
    redis.call("SET", ViewCounter.key("flushing", video.id, batch), 5) # its DEL never happened
    ViewCounter.flush
    expect(video.reload.view_count).to eq(5)
  end

  it "counts every view exactly once while views and flushes run at the same time" do
    videos = Array.new(3) { bare_video }
    stop = false
    flushers = Array.new(3) { Thread.new { ActiveRecord::Base.connection_pool.with_connection { ViewCounter.flush until stop } } }
    counted = race(6) { |i| Array.new(200) { |n| ViewCounter.record(videos[n % 3], "#{i}-#{n % 150}") }.count(true) }
    stop = true
    flushers.each(&:join)
    ViewCounter.flush
    expect(counted).to eq([ 150 ] * 6)
    expect(videos.sum { |v| v.reload.view_count }).to eq(900)
  end

  it "counts a session again after the hour" do
    video = bare_video
    session = SecureRandom.uuid
    expect(ViewCounter.record(video, session)).to be(true)
    expect(ViewCounter.record(video, session)).to be(false)
    redis.call("DEL", ViewCounter.key("seen", video.id, session)) # expired
    expect(ViewCounter.record(video, session)).to be(true)
  end
end
