require "rails_helper"

RSpec.describe "Videos", type: :request do
  def media(url) = get(url)

  it "goes from upload to adaptive streaming" do
    video = ready_video
    api_get "/v1/videos/#{video.id}"
    expect(json.slice("state", "has_audio", "duration_seconds")).to eq("state" => "ready", "has_audio" => true, "duration_seconds" => 3.0)
    expect(json["renditions"].map { |r| r.values_at("name", "width", "height", "state") }).to eq([ [ "240p", 426, 240, "ready" ], [ "360p", 640, 360, "ready" ] ])
    expect(json["processing"]).to eq("tasks_done" => 12, "tasks_total" => 12) # probe, thumbnail, audio, 2 x (3 segments + package), publish

    api_get "/v1/videos/#{video.id}/play", as: nil
    play = json
    expect(play["renditions"]).to eq(%w[240p 360p])

    media play["master_url"]
    expect(response.media_type).to eq("application/vnd.apple.mpegurl")
    master = response.body
    expect(master).to include('#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio"', 'RESOLUTION=426x240,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="audio"', "RESOLUTION=640x360")
    query = play["master_url"].split("?").last

    media "/media/#{video.id}/360p/index.m3u8?#{query}"
    expect(response.body.scan(/#EXTINF:([\d.]+)/).flatten).to eq(%w[1.000 1.000 1.000])
    media "/media/#{video.id}/360p/seg_00001.ts?#{query}"
    expect([ response.status, response.media_type, response.headers["Cache-Control"] ]).to eq([ 200, "video/mp2t", "max-age=31536000, public, immutable" ])
    expect(response.body.bytesize).to eq(Segment.joins(:rendition).find_by(renditions: { name: "360p" }, index: 1).bytes)
    media "/media/#{video.id}/audio/index.m3u8?#{query}"
    expect(response.body.scan(/#EXTINF:([\d.]+)/).flatten.sum(&:to_f)).to be_within(0.1).of(3.0)
    media play["thumbnail_url"]
    expect(response.media_type).to eq("image/jpeg")
  end

  it "plays every rendition without a decoding error, across the joins of segments" do
    video = ready_video
    playlist = File.join(Dir.mktmpdir, "check.m3u8")
    rendition = video.renditions.find_by!(name: "360p")
    File.write(playlist, Playlist.media(rendition.segments.order(:index), "x").gsub(/\?x$/, "").gsub(/^seg_/, "#{rendition.dir}/seg_"))
    out = IO.popen([ "ffmpeg", "-nostdin", "-v", "warning", "-protocol_whitelist", "file", "-allowed_extensions", "ALL", "-i", playlist, "-f", "null", "-" ], err: %i[child out], &:read)
    expect(out).to eq("")
  end

  it "keeps a video upright that a phone filmed upright" do
    video = ready_video(path: TestVideos.upright)
    expect(video.slice(:width, :height)).to eq("width" => 240, "height" => 320)
    expect(video.renditions.pictures.order(:height).pluck(:width, :height).first).to eq([ 180, 240 ])
  end

  it "takes a video whose sound is longer than its picture" do
    video = ready_video(path: TestVideos.long_music)
    expect([ video.state, video.error ]).to eq([ "ready", nil ])
  end

  it "lets the owner empty the description" do
    video = ready_video
    api_patch("/v1/videos/#{video.id}", { description: "Old" })
    api_patch("/v1/videos/#{video.id}", { description: "" })
    expect([ response.status, video.reload.description ]).to eq([ 200, "" ])
  end

  it "deletes a video in the moment a task writes its result" do
    video = upload!
    probe = TaskQueue.claim("w")
    held, go = Queue.new, Queue.new
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TaskQueue.complete(probe) do
          held << true
          go.pop
          Video.find(video.id).update!(duration_ms: 2000)
        end
        :done
      rescue StandardError => e
        e
      end
    end
    held.pop
    Thread.new { sleep 0.3; go << true }
    api_delete("/v1/videos/#{video.id}")
    expect([ response.status, worker.value ]).to eq([ 204, :done ])
    expect(video.reload.state).to eq("deleted")
  end

  it "accepts only its own signed links, until they expire" do
    video = ready_video
    query = MediaUrl.query(video.id)
    other = ready_video(owner: "Bob")
    media "/media/#{video.id}/master.m3u8?#{query.sub(/sig=\h+/, "sig=#{'0' * 32}")}"
    expect(response).to have_http_status(:forbidden)
    media "/media/#{other.id}/master.m3u8?#{query}" # a link for one video opens no other
    expect(response).to have_http_status(:forbidden)
    media "/media/#{video.id}/240p/seg_00000.ts"
    expect(response).to have_http_status(:forbidden)
    travel(Media.settings.url_seconds + 1) do
      media "/media/#{video.id}/240p/seg_00000.ts?#{query}"
      expect(response).to have_http_status(:forbidden)
    end
    media "/media/#{video.id}/240p/seg_00099.ts?#{query}"
    expect(response).to have_http_status(:not_found)
    media "/media/#{video.id}/1080p/index.m3u8?#{query}"
    expect(response).to have_http_status(:not_found)
  end

  it "shows a private video to its owner only, and an unlisted one to whoever has the link" do
    secret = ready_video(visibility: "private")
    link = ready_video(visibility: "unlisted")
    ready_video(visibility: "public")
    [ "/v1/videos/#{secret.id}", "/v1/videos/#{secret.id}/play" ].each do |path|
      api_get path, as: "Bob"
      expect(failure).to eq([ 404, "not_found" ]), path
      api_get path, as: nil
      expect(failure).to eq([ 404, "not_found" ]), path
      api_get path
      expect(response).to have_http_status(:ok)
    end
    api_post "/v1/videos/#{secret.id}/views", { session_id: SecureRandom.uuid }, as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])

    api_get "/v1/videos/#{link.id}", as: nil
    expect(json).not_to have_key("processing") # the owner's part
    api_get "/v1/videos", as: nil
    expect(json["videos"].map { |v| v["visibility"] }).to eq([ "public" ])
    api_get "/v1/channels/#{user.id}/videos", as: "Bob"
    expect(json["videos"].size).to eq(1)
    api_get "/v1/channels/#{user.id}/videos"
    expect(json["videos"].size).to eq(3)
  end

  it "shows a processing video to its owner, with progress" do
    video = upload!
    api_get "/v1/videos/#{video.id}"
    expect(json.slice("state", "processing", "renditions")).to eq("state" => "processing", "processing" => { "tasks_done" => 0, "tasks_total" => 1 }, "renditions" => [])
    api_get "/v1/videos/#{video.id}/play"
    expect(failure).to eq([ 409, "not_ready" ])
    api_get "/v1/videos/#{video.id}", as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])
    api_get "/v1/channels/#{user.id}/videos", as: "Bob"
    expect(json["videos"]).to eq([])
  end

  it "lets the owner edit, and nobody else" do
    video = ready_video
    api_patch "/v1/videos/#{video.id}", { title: "  Sunset  ", description: "Line one\nline two", visibility: "unlisted" }
    expect(json.values_at("title", "description", "visibility")).to eq([ "Sunset", "Line one\nline two", "unlisted" ])
    [ { title: "" }, { title: "x" * 101 }, { title: 5 }, { visibility: "friends" }, { description: "x" * 5001 } ].each do |change|
      api_patch "/v1/videos/#{video.id}", change
      expect(failure).to eq([ 422, "invalid" ]), change.inspect
    end
    api_patch "/v1/videos/#{video.id}", { title: "Mine now" }, as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])
    api_delete "/v1/videos/#{video.id}", as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])
  end

  it "deletes at once for viewers, and removes the files a little later" do
    video = ready_video
    dir = Media.video_dir(video.id)
    api_delete "/v1/videos/#{video.id}"
    expect(response).to have_http_status(:no_content)
    api_get "/v1/videos/#{video.id}"
    expect(failure).to eq([ 404, "not_found" ])
    media "/media/#{video.id}/master.m3u8?#{MediaUrl.query(video.id)}"
    expect(response).to have_http_status(:not_found)

    expect(process!).to eq([]) # the purge waits a lease
    expect(Dir.exist?(dir)).to be(true)
    Task.where(kind: "purge").update_all(run_after: 1.second.ago)
    expect(process!).to eq([ [ "purge", :done ] ])
    expect([ Dir.exist?(dir), File.exist?(video.upload.source_path) ]).to eq([ false, false ])
  end

  it "pages through the feed without skipping or repeating" do
    owner = user
    upload = owner.uploads.create!(filename: "x", size: 1, sha256: "0" * 64, expires_at: 1.day.from_now)
    25.times { |i| Video.create!(user: owner, upload: owner.uploads.create!(upload.attributes.except("id")), title: "v#{i}", visibility: "public", state: "ready", published_at: Time.current) }
    api_get "/v1/videos", as: nil
    first = json
    get "/v1/videos?cursor=#{CGI.escape(first['next_cursor'])}"
    expect(first["videos"].size + json["videos"].size).to eq(25)
    expect((first["videos"] + json["videos"]).map { |v| v["title"] }).to eq(Array.new(25) { |i| "v#{24 - i}" })
    expect(json["next_cursor"]).to be_nil
    get "/v1/videos?cursor=nonsense"
    expect(failure).to eq([ 422, "invalid" ])
  end

  it "counts a view once per session, within seconds" do
    video = ready_video
    sessions = Array.new(2) { SecureRandom.uuid }
    results = [ sessions[0], sessions[0], sessions[1] ].map do |session_id|
      api_post "/v1/videos/#{video.id}/views", { session_id: }, as: nil
      json["counted"]
    end
    expect(results).to eq([ true, false, true ])
    expect(video.reload.view_count).to eq(0) # not yet
    ViewCounter.flush
    expect(video.reload.view_count).to eq(2)

    api_post "/v1/videos/#{video.id}/views", { session_id: "me" }, as: nil
    expect(failure).to eq([ 422, "invalid" ])
    allow(ViewCounter).to receive(:record).and_raise(RedisClient::CannotConnectError)
    api_post "/v1/videos/#{video.id}/views", { session_id: sessions[0] }, as: nil
    expect(failure).to eq([ 503, "unavailable" ])
  end

  it "creates channels" do
    api_post "/v1/users", { name: "  Cooking with Ann " }, as: nil
    expect(response).to have_http_status(:created)
    token = json["token"]
    get "/v1/me", headers: { "Authorization" => "Bearer #{token}" }
    expect(json["name"]).to eq("Cooking with Ann")
    [ {}, { name: "" }, { name: "x" * 51 }, { name: [ "a" ] } ].each do |body|
      api_post "/v1/users", body, as: nil
      expect(failure).to eq([ 422, "invalid" ]), body.inspect
    end
    get "/v1/me", headers: { "Authorization" => "Bearer nope" }
    expect(failure).to eq([ 401, "unauthorized" ])
  end
end
