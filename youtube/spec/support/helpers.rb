module VideoHelpers
  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]

  # Channels by name, with their tokens.
  def channel(name = "Ann")
    @channels ||= {}
    @channels[name] ||= User.create_with_token!(name:)
  end

  def user(name = "Ann") = channel(name).first
  def auth(name = "Ann") = { "Authorization" => "Bearer #{channel(name).last}" }

  def api_get(path, as: "Ann") = get(path, headers: as ? auth(as) : {})
  def api_post(path, params = {}, as: "Ann") = post(path, params:, headers: as ? auth(as) : {}, as: :json)
  def api_patch(path, params = {}, as: "Ann") = patch(path, params:, headers: auth(as), as: :json)
  def api_delete(path, as: "Ann") = delete(path, headers: auth(as))

  # A finished upload, without HTTP.
  def upload!(path = TestVideos.with_audio, owner: "Ann", visibility: "public", chunk: 64 * 1024)
    data = File.binread(path)
    upload = user(owner).uploads.create!(filename: File.basename(path), size: data.bytesize, sha256: Digest::SHA256.hexdigest(data),
                                         visibility:, expires_at: 1.day.from_now)
    (0...data.bytesize).step(chunk) { |offset| UploadWriter.append(upload.reload, offset, data.byteslice(offset, chunk)) }
    upload.reload.video
  end

  # Runs every task there is, as one worker would.
  def process!(worker: "spec")
    outcomes = []
    while (task = TaskQueue.claim(worker))
      outcomes << [ task.kind, TaskQueue.run(task) ]
    end
    outcomes
  end

  def ready_video(owner: "Ann", visibility: "public", path: TestVideos.with_audio)
    video = upload!(path, owner:, visibility:)
    process!
    video.reload
  end

  # Runs the block in N threads released at the same moment, each with its own connection.
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          yield index
        rescue StandardError => e
          e
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |config| config.include VideoHelpers }
