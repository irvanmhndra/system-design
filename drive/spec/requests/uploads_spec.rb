require "rails_helper"

RSpec.describe "Uploads" do
  it "stores a file in chunks and gives the same bytes back" do
    body = upload(ana, "hello ", "world", name: "greeting.txt")

    expect(response).to have_http_status(:created)
    expect(body).to include("status" => "completed", "missing" => [])
    expect(body["node"]).to include("name" => "greeting.txt", "version" => 1, "size" => 11, "role" => "owner")
    expect(download(ana, body["node"]["id"])).to eq("hello world")
    expect(ana.reload.used_bytes).to eq(11)
    expect(ObjectStore.list("staging/#{body["id"]}/")).to be_empty
  end

  it "accepts an empty file and a file that repeats a chunk" do
    expect(upload(ana, name: "empty")["node"]).to include("size" => 0, "version" => 1)
    body = upload(ana, "ab", "ab", "ab", name: "repeats")
    expect(download(ana, body["node"]["id"])).to eq("ababab")
  end

  it "asks only for the chunks that changed" do
    file = new_file(ana, "one", "two", "three")
    start_upload(ana, "one", "TWO", "three", node_id: file.id, base_version: 1)
    expect(@missing.pluck("sha256")).to eq([ sha("TWO") ])
  end

  it "resumes: GET lists what's still missing" do
    start_upload(ana, "one", "two", name: "a")
    put_object(@missing.first["url"], "one")

    api_get "/v1/uploads/#{@upload_id}", ana
    expect(json["missing"].pluck("sha256")).to eq([ sha("two") ])

    api_post "/v1/uploads/#{@upload_id}/complete", ana
    expect(response).to have_http_status(:conflict)
    expect(error_code).to eq("chunks_missing")
  end

  describe "deduplication" do
    it "stores the same content once, for everyone" do
      new_file(ana, "shared content")
      new_file(budi, "shared content")
      expect(Chunk.count).to eq(1)
      expect([ ana, budi ].map { |user| user.reload.used_bytes }).to eq([ 14, 14 ])
    end

    it "never reveals that someone else has a chunk" do
      new_file(ana, "ana's secret")
      start_upload(budi, "ana's secret", name: "guess")
      expect(@missing.size).to eq(1)

      # Knowing the hash isn't enough: without the bytes there's no file.
      api_post "/v1/uploads/#{@upload_id}/complete", budi
      expect(error_code).to eq("chunks_missing")
    end

    it "lets an editor reuse the chunks of the file they're editing" do
      file = new_file(ana, "one", "two")
      share(file, with: budi, role: "editor")
      start_upload(budi, "one", "two!", node_id: file.id, base_version: 1)
      expect(@missing.pluck("sha256")).to eq([ sha("two!") ])
    end
  end

  describe "retries" do
    it "completes once however often it's called" do
      first = upload(ana, "x", name: "a")
      api_post "/v1/uploads/#{first["id"]}/complete", ana
      expect(response).to have_http_status(:ok)
      expect(json["node"]).to eq(first["node"])
      expect(FileVersion.count).to eq(1)
    end

    it "completes once when called 5 times at the same moment" do
      start_upload(ana, "x", "y", name: "a")
      send_missing(%w[x y])
      results = race(5) { Uploads::Complete.call(user: User.find(ana.id), upload: Upload.find(@upload_id)) }

      expect(results.grep(Exception)).to eq([])
      expect(results.count { |_, created| created }).to eq(1)
      expect(FileVersion.count).to eq(1)
      expect(ana.reload.used_bytes).to eq(2)
    end

    it "returns the same upload for a repeated Idempotency-Key" do
      headers = { "Idempotency-Key" => "k1" }
      first = start_upload(ana, "x", name: "a", headers:)
      expect(response).to have_http_status(:created)
      again = start_upload(ana, "x", name: "a", headers:)
      expect(response).to have_http_status(:ok)
      expect(again["id"]).to eq(first["id"])

      start_upload(ana, "different", name: "a", headers:)
      expect(response).to have_http_status(:conflict)
      expect(error_code).to eq("idempotency_key_reused")
    end

    it "creates one upload when the same key arrives 5 times at once" do
      ana
      results = race(5) { Uploads::Create.call(user: User.find(ana.id), chunks: manifest("x"), name: "a", idempotency_key: "k") }
      expect(results.grep(Exception)).to eq([])
      expect(results.map { |upload, _| upload.id }.uniq.size).to eq(1)
    end
  end

  describe "two devices edit the same version" do
    let!(:file) { new_file(ana, "v1", name: "report.txt") }

    before { upload(ana, "laptop", node_id: file.id, base_version: 1) }

    it "refuses to overwrite the newer version" do
      upload(ana, "phone", node_id: file.id, base_version: 1)
      expect(response).to have_http_status(:conflict)
      expect(error_code).to eq("version_conflict")
      expect(download(ana, file.id)).to eq("laptop")
    end

    it "keeps both with on_conflict=copy" do
      copy = upload(ana, "phone", node_id: file.id, base_version: 1, on_conflict: "copy")["node"]
      expect(copy["name"]).to eq("report (ana's conflicted copy #{Date.current}).txt")
      expect(download(ana, copy["id"])).to eq("phone")
      expect(download(ana, file.id)).to eq("laptop")

      again = upload(ana, "tablet", node_id: file.id, base_version: 1, on_conflict: "copy")["node"]
      expect(again["name"]).to eq("report (ana's conflicted copy #{Date.current} 2).txt")
    end

    it "lets exactly one of 5 simultaneous edits win" do
      ids = Array.new(5) do |i|
        start_upload(ana, "edit #{i}", node_id: file.id, base_version: 2)
        send_missing([ "edit #{i}" ])
        @upload_id
      end
      results = race(5) { |i| Uploads::Complete.call(user: User.find(ana.id), upload: Upload.find(ids[i])) }

      expect(results.grep(AppError).map(&:code)).to eq([ "version_conflict" ] * 4)
      expect(file.reload.version).to eq(3)
    end

    it "is no conflict to rename while someone uploads" do
      start_upload(ana, "v3", node_id: file.id, base_version: 2)
      api_patch "/v1/nodes/#{file.id}", ana, params: { name: "final.txt", lock_version: file.lock_version }
      send_missing([ "v3" ])
      api_post "/v1/uploads/#{@upload_id}/complete", ana
      expect(json["node"]).to include("name" => "final.txt", "version" => 3)
    end
  end

  describe "quota" do
    before { ana.update!(quota_bytes: 10) }

    it "refuses early when it can't fit" do
      start_upload(ana, "12345678901", name: "big")
      expect(response).to have_http_status(:insufficient_storage)
      expect(error_code).to eq("quota_exceeded")
    end

    it "never goes over, even with parallel uploads" do
      ids = Array.new(3) do |i|
        start_upload(ana, "12345#{i}", name: "f#{i}")
        send_missing([ "12345#{i}" ])
        @upload_id
      end
      results = race(3) { |i| Uploads::Complete.call(user: User.find(ana.id), upload: Upload.find(ids[i])) }
      expect(results.grep(AppError).map(&:code)).to eq([ "quota_exceeded" ] * 2)
      expect(ana.reload.used_bytes).to eq(6)
      expect(Node.where(kind: "file").count).to eq(1) # a failed one leaves nothing behind
    end

    it "charges the owner of the folder, not the uploader" do
      folder = new_folder(ana, "Team")
      share(folder, with: budi, role: "editor")
      new_file(budi, "12345", parent: folder)
      expect([ ana, budi ].map { |user| user.reload.used_bytes }).to eq([ 5, 0 ])
    end
  end

  describe "invalid requests" do
    it "rejects bad manifests" do
      [ nil, "x", [ "x" ], [ {} ], [ { sha256: "zz", size: 1 } ], [ { sha256: sha("a"), size: 0 } ],
        [ { sha256: sha("a"), size: Chunk::MAX_SIZE + 1 } ], [ { sha256: sha("a"), size: "1" } ] ].each do |chunks|
        api_post "/v1/uploads", ana, params: { chunks:, name: "a" }
        expect([ response.status, error_code ]).to eq([ 422, "invalid_chunks" ]), chunks.inspect
      end
    end

    it "rejects bad targets" do
      folder = new_folder(ana, "Docs")
      file = new_file(ana, "x")
      { { node_id: folder.id, base_version: 1 } => "not_a_file", { node_id: file.id } => "base_version_required",
        { parent_id: file.id, name: "a" } => "not_a_folder", { name: "a/b" } => "invalid", { name: "" } => "invalid",
        { name: "a", on_conflict: "merge" } => "invalid_on_conflict" }.each do |params, code|
        start_upload(ana, "x", **params)
        expect([ response.status, error_code ]).to eq([ 422, code ])
      end
    end

    it "refuses a name that's taken, ignoring case" do
      new_file(ana, "x", name: "Notes.txt")
      upload(ana, "y", name: "notes.TXT")
      expect([ response.status, error_code ]).to eq([ 409, "name_taken" ])
    end

    it "refuses an expired upload" do
      start_upload(ana, "x", name: "a")
      travel_to(25.hours.from_now) do
        api_post "/v1/uploads/#{@upload_id}/complete", ana
        expect([ response.status, error_code ]).to eq([ 410, "upload_expired" ])
      end
    end

    it "hides other people's uploads" do
      start_upload(ana, "x", name: "a")
      api_get "/v1/uploads/#{@upload_id}", budi
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "the object store" do
    before { start_upload(ana, "hello", name: "a") }

    let(:url) { @missing.first["url"] }

    it "only takes the exact bytes the URL was signed for" do
      [ "HELLO", "hell", "hello!" ].each do |bytes|
        put_object(url, bytes)
        expect([ response.status, error_code ]).to eq([ 422, "bad_object" ])
      end
      put_object(url, "hello")
      expect(response).to have_http_status(:no_content)
    end

    it "refuses forged, expired and misused URLs" do
      put_object("#{url}x", "hello")
      expect(response).to have_http_status(:forbidden)
      get URI(url).path # signed for PUT
      expect(response).to have_http_status(:forbidden)
      travel_to(2.hours.from_now) { put_object(url, "hello") }
      expect(response).to have_http_status(:forbidden)
    end

    it "is 404 when the object is gone" do
      get URI(ObjectStore.presign_get("chunks/aa/none")).path
      expect(response).to have_http_status(:not_found)
    end
  end

  it "refuses a base_version that can't exist" do
    file = new_file(ana, "v1")
    start_upload(ana, "v2", node_id: file.id, base_version: 3_000_000_000)
    expect(response).to have_http_status(:unprocessable_content)
  end
end
