require "rails_helper"

RSpec.describe TaskQueue do
  def bare_video
    owner = user
    upload = owner.uploads.create!(filename: "x", size: 1, sha256: "0" * 64, expires_at: 1.day.from_now, state: "complete")
    Video.create!(user: owner, upload:, title: "x", visibility: "public", state: "processing")
  end

  def task(video, kind = "thumbnail", **attributes) = Task.create!(video:, kind:, state: "ready", max_attempts: 3, **attributes)

  # The lease ran out (the worker died): Postgres's clock decides, so move the lease.
  def expire(task) = Task.where(id: task.id).update_all(lease_until: 1.minute.ago)

  it "gives each task to one worker, however many ask at once" do
    video = bare_video
    5.times { task(video) }
    claimed = race(12) { |i| TaskQueue.claim("w#{i}") }
    expect(claimed.compact.map(&:id).sort).to eq(Task.pluck(:id).sort)
    expect(claimed.compact.map(&:lease_owner).uniq.size).to eq(5)
  end

  it "takes a task back from a worker that stopped renewing its lease, and fences the old one off" do
    t = task(bare_video)
    frozen = TaskQueue.claim("a")
    expect(TaskQueue.claim("b")).to be_nil # still leased
    expect(TaskQueue.heartbeat(frozen)).to be(true)

    expire(frozen)
    taken = TaskQueue.claim("b")
    expect([ taken.id, taken.attempts ]).to eq([ t.id, 2 ])

    # The frozen worker wakes up: it can't renew, finish or fail what isn't its own.
    expect(TaskQueue.heartbeat(frozen)).to be(false)
    expect { TaskQueue.complete(frozen) { raise "the result must not be written" } }.to raise_error(TaskQueue::Fenced)
    expect(TaskQueue.fail!(frozen, "late", again: false)).to be(false)
    expect(t.reload.attributes.values_at("state", "lease_owner")).to eq([ "running", taken.lease_owner ])
    TaskQueue.complete(taken) { }
    expect(t.reload.state).to eq("done")
  end

  it "stops a running step whose lease was lost, as :lost" do
    t = task(bare_video)
    claimed = TaskQueue.claim("a")
    Media.settings.lease_seconds = 0 # every keep_going call renews
    step = Steps.for(claimed)
    allow(Steps).to receive(:for).and_return(step)
    allow(step).to receive(:perform) do |keep_going|
      Task.where(id: t.id).update_all(lease_owner: "someone else")
      keep_going.call ? :ran_on : raise(Ffmpeg::Interrupted)
    end
    expect(TaskQueue.run(claimed)).to eq(:lost)
  ensure
    Media.settings.lease_seconds = 30
  end

  it "retries with growing waits, then gives up and fails the video" do
    video = bare_video
    t = task(video, "probe")
    allow(Steps).to receive(:for).and_wrap_original do |original, claimed|
      original.call(claimed).tap { |step| allow(step).to receive(:perform).and_raise(IOError, "disk hiccup") }
    end
    expect(TaskQueue.run(TaskQueue.claim("a"))).to eq(:retry)
    expect(TaskQueue.run(TaskQueue.claim("a"))).to eq(:retry)
    expect(TaskQueue.run(TaskQueue.claim("a"))).to eq(:failed)
    expect(t.reload.attributes.values_at("state", "attempts", "last_error")).to eq([ "failed", 3, "IOError: disk hiccup" ])
    expect(video.reload.attributes.values_at("state", "error")).to eq([ "failed", "probe failed: IOError: disk hiccup" ])

    Media.settings.retry_seconds = 2
    waits = (1..4).map { |attempt| TaskQueue.backoff(attempt) }
    expect(waits.zip([ 2, 4, 8, 16 ])).to all(satisfy { |wait, base| wait.between?(base * 0.8, base * 1.2) })
  ensure
    Media.settings.retry_seconds = 0
  end

  it "doesn't run a task again before its backoff is over" do
    t = task(bare_video, run_after: 1.minute.from_now)
    expect(TaskQueue.claim("a")).to be_nil
    Task.where(id: t.id).update_all(run_after: 1.second.ago)
    expect(TaskQueue.claim("a").id).to eq(t.id)
  end

  it "gives up on a task whose worker died every time (a poison task)" do
    video = bare_video
    t = task(video, "probe")
    3.times do
      expect(TaskQueue.claim("a")).to be_present # and the worker dies
      expire(t)
    end
    expect(TaskQueue.claim("a")).to be_nil
    expect(t.reload.attributes.values_at("state", "attempts")).to eq([ "failed", 4 ])
    expect(video.reload.error).to eq("probe failed: gave up after 3 attempts: the worker never finished it")
  end

  it "makes a task ready when the last of the tasks it waits for is done, even if they finish at once" do
    video = bare_video
    parts = Array.new(8) { task(video) }
    waiting = task(video, "publish", state: "waiting", pending_deps: 8)
    parts.each { |part| TaskEdge.create!(task_id: waiting.id, depends_on_id: part.id) }
    claimed = parts.map { |part| TaskQueue.claim("w#{part.id}") }
    race(8) { |i| TaskQueue.complete(claimed[i]) { } }
    expect(waiting.reload.attributes.values_at("state", "pending_deps")).to eq([ "ready", 0 ])
  end

  it "cancels a video's tasks, and its running ones stop at the next heartbeat" do
    video = bare_video
    running = task(video)
    other = task(video)
    claimed = TaskQueue.claim("a")
    TaskQueue.cancel(video.tasks)
    expect(TaskQueue.heartbeat(claimed)).to be(false)
    expect([ running.reload.state, other.reload.state ]).to eq(%w[cancelled cancelled])
    expect(TaskQueue.claim("b")).to be_nil
  end

  describe "a real video" do
    it "plays as soon as the lowest rendition is ready, and adds the others when they are" do
      video = upload!
      expect(TaskQueue.run(TaskQueue.claim("a"))).to eq(:done) # the probe, which plans the rest
      later = video.tasks.where(rendition: "360p")
      later.update_all(run_after: 1.hour.from_now)
      process!
      expect(video.reload.state).to eq("ready")
      expect(video.renditions.pictures.order(:height).pluck(:name, :state)).to eq([ %w[240p ready], %w[360p pending] ])
      expect(Playlist.master(video.renditions.ready.order(:height), "q")).not_to include("360p")

      later.update_all(run_after: 1.second.ago)
      process!
      expect(video.renditions.pluck(:state)).to all(eq("ready"))
      expect(Playlist.master(video.renditions.ready.order(:height), "q")).to include("360p")
    end

    it "leaves out a higher rendition that fails, and plays the rest" do
      video = upload!
      allow(Steps).to receive(:for).and_wrap_original do |original, claimed|
        original.call(claimed).tap { |step| allow(step).to receive(:perform).and_raise(TaskQueue::Permanent, "broken encoder") if claimed.rendition == "360p" && claimed.kind == "transcode" }
      end
      process!
      expect(video.reload.state).to eq("ready")
      expect(video.renditions.pictures.order(:height).pluck(:name, :state)).to eq([ %w[240p ready], %w[360p failed] ])
      expect(video.tasks.where(rendition: "360p").pluck(:state).uniq.sort).to eq(%w[cancelled failed])
    end

    it "fails the video when the lowest rendition fails" do
      video = upload!
      allow(Steps).to receive(:for).and_wrap_original do |original, claimed|
        original.call(claimed).tap { |step| allow(step).to receive(:perform).and_raise(TaskQueue::Permanent, "broken encoder") if claimed.rendition == "240p" && claimed.kind == "package" }
      end
      process!
      expect(video.reload.attributes.values_at("state", "error")).to eq([ "failed", "package failed: broken encoder" ])
      expect(video.tasks.where(state: %w[ready waiting running])).to be_empty
    end

    it "doesn't let a worker that lost its tasks change any file when it wakes up" do
      video = upload!
      expect(TaskQueue.run(TaskQueue.claim("a"))).to eq(:done) # the probe
      stale = []
      stale << TaskQueue.claim("frozen") until stale.last&.kind == "transcode"
      stale.each { |t| expire(t) } # it froze; the others take over and finish
      process!
      expect(video.reload.state).to eq("ready")
      files = -> { Dir.glob("#{Media.video_dir(video.id)}/**/*").select { |f| File.file?(f) }.to_h { |f| [ f, Digest::SHA256.file(f).hexdigest ] } }
      before = files.call

      expect(stale.map { |t| TaskQueue.run(t) }).to all(eq(:lost))
      expect(files.call).to eq(before)
    end

    it "refuses a file in a format it doesn't take: a playlist that points at the server's files" do
      path = Rails.root.join("tmp/fixtures/sneaky.mp4")
      File.write(path, "#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\nfile://#{TestVideos.with_audio}\n#EXT-X-ENDLIST\n")
      video = upload!(path.to_s)
      expect(process!).to eq([ [ "probe", :failed ] ])
      expect(video.reload.error).to eq("probe failed: the file isn't a video ffprobe can read")
    end

    it "refuses text that ffprobe could read as ANSI art" do
      path = Rails.root.join("tmp/fixtures/notes.mp4")
      File.write(path, "these are my notes, not a video\n" * 5000)
      video = upload!(path.to_s)
      expect(process!).to eq([ [ "probe", :failed ] ])
      expect(video.reload.error).to eq("probe failed: the file isn't a video ffprobe can read")
    end

    it "refuses a file that isn't a video, at once" do
      path = Rails.root.join("tmp/fixtures/not-a-video.mp4")
      File.write(path, "hello " * 1000)
      video = upload!(path.to_s)
      expect(process!).to eq([ [ "probe", :failed ] ])
      expect(video.reload.attributes.values_at("state", "error")).to eq([ "failed", "probe failed: the file isn't a video ffprobe can read" ])
    end

    it "makes a video without sound, and its playlist has no audio" do
      video = ready_video(path: TestVideos.silent)
      expect([ video.state, video.has_audio, video.renditions.pluck(:kind).uniq ]).to eq([ "ready", false, [ "video" ] ])
      master = Playlist.master(video.renditions.ready.order(:height), "q")
      expect(master).not_to include("AUDIO", "mp4a")
    end

    it "gets the same result when every task is taken over halfway by another worker" do
      video = upload!
      while (t = TaskQueue.claim("first"))
        # The first worker runs the step and dies before its commit...
        expect { Steps.for(t).perform(-> { true }) }.not_to raise_error
        expire(t)
        # ...and the second does it all again.
        expect(TaskQueue.run(TaskQueue.claim("second"))).to eq(:done)
      end
      expect(video.reload.state).to eq("ready")
      expect(video.renditions.flat_map { |r| r.segments.map { |s| File.size(r.segment_path(s.index)) == s.bytes } }).to all(be(true))
      # The dead worker's scratch files stay until they are old enough to be litter.
      litter = Dir.glob("#{Media.video_dir(video.id)}/**/*.tmp")
      expect(litter).not_to be_empty
      expect(Media.sweep_scratch).to eq(0)
      travel(3.hours) { expect(Media.sweep_scratch).to eq(litter.size) }
      expect(Dir.glob("#{Media.video_dir(video.id)}/**/*.tmp")).to eq([])
    end
  end
end
