require "rails_helper"

RSpec.describe "Resumable uploads", type: :request do
  let(:data) { File.binread(TestVideos.with_audio) }
  let(:sha) { Digest::SHA256.hexdigest(data) }

  def start(size: data.bytesize, sha256: sha, **extra) = api_post("/v1/uploads", { filename: "trip.mp4", size:, sha256:, **extra })

  def send_chunk(id, offset, bytes, as: "Ann")
    patch "/v1/uploads/#{id}", params: bytes, headers: auth(as).merge("Upload-Offset" => offset.to_s, "Content-Type" => "application/offset+octet-stream")
  end

  it "takes the file in chunks, goes on after a break, and starts processing" do
    start(visibility: "unlisted", title: "Our trip")
    expect(response).to have_http_status(:created)
    id = json["id"]
    expect(response.headers["Location"]).to eq("/v1/uploads/#{id}")

    send_chunk(id, 0, data.byteslice(0, 100_000))
    expect(json["offset"]).to eq(100_000)

    # The connection broke: where was it?
    head "/v1/uploads/#{id}", headers: auth
    expect(response).to have_http_status(:no_content)
    expect(response.headers.values_at("Upload-Offset", "Upload-Length")).to eq([ "100000", data.bytesize.to_s ])

    # The first chunk again (its answer was lost): refused, with where to go on.
    send_chunk(id, 0, data.byteslice(0, 100_000))
    expect(failure).to eq([ 409, "offset_mismatch" ])
    expect(response.headers["Upload-Offset"]).to eq("100000")

    send_chunk(id, 100_000, data.byteslice(100_000..))
    expect(json.slice("state", "offset")).to eq("state" => "complete", "offset" => data.bytesize)
    video = Video.find(json["video_id"])
    expect([ video.title, video.visibility, video.state ]).to eq([ "Our trip", "unlisted", "processing" ])
    expect(File.binread(video.upload.source_path)).to eq(data)
    expect(File.exist?(video.upload.part_path)).to be(false)
    expect(video.tasks.pluck(:kind, :state)).to eq([ %w[probe ready] ])
  end

  it "cuts bytes that were written but never committed" do
    start
    id = json["id"]
    send_chunk(id, 0, data.byteslice(0, 1000))
    File.open(Upload.find(id).part_path, "ab") { |f| f.write("junk from a request that crashed before its commit") }
    send_chunk(id, 1000, data.byteslice(1000..))
    expect(json["state"]).to eq("complete")
    expect(Digest::SHA256.file(Upload.find(id).source_path).hexdigest).to eq(sha)
  end

  it "cuts uncommitted bytes that reach past the end of the file" do
    start
    id = json["id"]
    send_chunk(id, 0, data.byteslice(0...-10))
    File.open(Upload.find(id).part_path, "ab") { |f| f.write("x" * 100) } # a longer chunk that never committed
    send_chunk(id, data.bytesize - 10, data.byteslice(-10..))
    expect(json["state"]).to eq("complete")
    expect(File.binread(Upload.find(id).source_path)).to eq(data)
  end

  it "refuses a file that isn't the one announced" do
    start(sha256: "0" * 64)
    send_chunk(json["id"], 0, data)
    expect(failure).to eq([ 422, "checksum_mismatch" ])
    upload = Upload.last
    expect([ upload.state, upload.video ]).to eq([ "failed", nil ])
    expect(File.exist?(upload.part_path)).to be(false)
    send_chunk(upload.id, data.bytesize, "x")
    expect(failure).to eq([ 409, "not_uploading" ])
  end

  it "takes one of two chunks sent for the same offset at once" do
    start
    upload = Upload.find(json["id"])
    results = race(2) { UploadWriter.append(Upload.find(upload.id), 0, data.byteslice(0, 5000)) }
    expect(results.map(&:class)).to contain_exactly(Upload, UploadWriter::OffsetMismatch)
    expect(upload.reload.offset).to eq(5000)
  end

  it "checks what it is given" do
    start(size: 0)
    expect(failure).to eq([ 422, "invalid" ])
    start(size: "100")
    expect(failure).to eq([ 422, "invalid" ])
    start(size: 3 * 1024**3)
    expect(failure).to eq([ 413, "too_large" ])
    start(sha256: "abc")
    expect(failure).to eq([ 422, "invalid" ])
    start(visibility: "secret")
    expect(failure).to eq([ 422, "invalid" ])
    api_post("/v1/uploads", { size: 10, sha256: sha })
    expect(failure).to eq([ 422, "invalid" ])

    start
    id = json["id"]
    send_chunk(id, 0, "")
    expect(failure).to eq([ 422, "invalid" ])
    send_chunk(id, "first", "abc")
    expect(failure).to eq([ 422, "invalid" ])
    send_chunk(id, 0, "x" * (data.bytesize + 1))
    expect(failure).to eq([ 422, "invalid" ])
    Media.settings.chunk_bytes = 10
    send_chunk(id, 0, "x" * 11)
    expect(failure).to eq([ 413, "too_large" ])
  ensure
    Media.settings.chunk_bytes = 8 * 1024 * 1024
  end

  it "is the uploader's alone" do
    start
    id = json["id"]
    api_get "/v1/uploads/#{id}", as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])
    head "/v1/uploads/#{id}", headers: auth("Bob")
    expect(response).to have_http_status(:not_found)
    send_chunk(id, 0, "x", as: "Bob")
    expect(failure).to eq([ 404, "not_found" ])
    api_delete "/v1/uploads/#{id}", as: "Bob"
    expect(failure).to eq([ 404, "not_found" ])
    api_get "/v1/uploads/#{id}", as: nil
    expect(failure).to eq([ 401, "unauthorized" ])
  end

  it "doesn't expire in the moment its last byte arrives" do
    upload = user.uploads.create!(filename: "a.mp4", size: 1, sha256: "0" * 64, expires_at: 1.minute.ago)
    held = Queue.new
    last_chunk = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Upload.transaction do
          Upload.lock.find(upload.id)
          held << true
          sleep 0.3
          Upload.where(id: upload.id).update_all(state: "complete")
        end
      end
    end
    held.pop
    Upload.expire!
    last_chunk.join
    expect(upload.reload.state).to eq("complete")
  end

  it "can be aborted, and expires when forgotten" do
    start
    first = json["id"]
    send_chunk(first, 0, "x")
    api_delete "/v1/uploads/#{first}"
    expect(response).to have_http_status(:no_content)
    expect(File.exist?(Upload.find(first).part_path)).to be(false)
    api_delete "/v1/uploads/#{first}"
    expect(failure).to eq([ 409, "not_uploading" ])

    start
    second = Upload.find(json["id"])
    send_chunk(second.id, 0, "x")
    travel_to(2.days.from_now) { Upload.expire! }
    expect([ second.reload.state, File.exist?(second.part_path) ]).to eq([ "expired", false ])
    api_get "/v1/uploads/#{second.id}"
    expect(json["state"]).to eq("expired")
  end
end
