require "rails_helper"

RSpec.describe "Housekeeping" do
  def collect = CollectGarbageJob.new.perform
  def stored?(bytes) = ObjectStore.exist?(Chunk.object_key(sha(bytes)))
  def age_chunks = Chunk.update_all(touched_at: 3.days.ago)

  describe PurgeTrashJob do
    it "deletes 30-day-old trash and refunds every version" do
      docs = new_folder(ana, "Docs")
      file = new_file(ana, "12345", parent: docs)
      upload(ana, "123", node_id: file.id, base_version: 1)
      new_file(ana, "12", name: "keep")
      Nodes::Trash.call(user: ana, node_id: docs.id)

      described_class.new.perform
      expect(Node.exists?(file.id)).to be(true)

      travel_to(31.days.from_now) { described_class.new.perform }
      expect(Node.where(id: [ docs.id, file.id ])).to be_empty
      expect(ana.reload.used_bytes).to eq(2)
    end

    it "copes with a trashed item inside a trashed folder" do
      docs = new_folder(ana, "Docs")
      file = new_file(ana, "12345", parent: docs)
      [ file, docs ].each { |node| Nodes::Trash.call(user: ana, node_id: node.id) }
      travel_to(31.days.from_now) { 2.times { described_class.new.perform } }
      expect(ana.reload.used_bytes).to eq(0)
    end
  end

  describe ExpireUploadsJob do
    it "drops abandoned uploads and their staged chunks" do
      start_upload(ana, "x", name: "a")
      send_missing([ "x" ])
      travel_to(25.hours.from_now) { described_class.new.perform }
      expect(Upload.find(@upload_id).status).to eq("expired")
      expect(ObjectStore.list("staging/#{@upload_id}/")).to be_empty
    end
  end

  describe CollectGarbageJob do
    it "deletes only chunks no version uses, and only after a while" do
      file = new_file(ana, "gone")
      new_file(ana, "used", name: "b")
      Node.delete(file.id)

      collect
      expect(stored?("gone")).to be(true)

      age_chunks
      collect
      expect([ stored?("gone"), stored?("used") ]).to eq([ false, true ])
      expect(Chunk.pluck(:sha256)).to eq([ sha("used") ])
    end

    it "leaves a chunk that an open upload was told not to send" do
      file = new_file(ana, "x")
      Node.delete(file.id)
      age_chunks
      start_upload(ana, "x", name: "again")
      expect(@missing).to eq([])
      collect
      api_post "/v1/uploads/#{@upload_id}/complete", ana
      expect(download(ana, json["node"]["id"])).to eq("x")
    end

    it "asks for the chunk again if it was deleted during the upload" do
      file = new_file(ana, "x")
      Node.delete(file.id)
      start_upload(ana, "x", name: "again")
      age_chunks # pretend the grace period didn't protect it
      collect

      api_post "/v1/uploads/#{@upload_id}/complete", ana
      expect(error_code).to eq("chunks_missing")
      api_get "/v1/uploads/#{@upload_id}", ana
      @missing = json["missing"]
      send_missing([ "x" ])
      api_post "/v1/uploads/#{@upload_id}/complete", ana
      expect(download(ana, json["node"]["id"])).to eq("x")
    end

    it "finishes a sweep that crashed halfway" do
      Node.delete(new_file(ana, "x").id)
      Chunk.update_all(condemned_at: Time.current)
      ObjectStore.delete(Chunk.object_key(sha("x")))
      collect
      expect(Chunk.count).to eq(0)
    end

    it "keeps its hands off a chunk that a version is being saved with" do
      Node.delete(new_file(ana, "x").id)
      start_upload(ana, "x", name: "again")
      age_chunks
      # The collector runs right between "the chunk is there" and "saved".
      allow(AppendVersion).to receive(:call).and_wrap_original do |original, **args|
        Thread.new { ActiveRecord::Base.connection_pool.with_connection { collect } }.join
        original.call(**args)
      end
      api_post "/v1/uploads/#{@upload_id}/complete", ana
      expect(response).to have_http_status(:created)
      collect
      expect(download(ana, json["node"]["id"])).to eq("x")
    end

    it "never deletes the bytes of a used chunk, even if one got condemned" do
      new_file(ana, "x")
      Chunk.update_all(condemned_at: Time.current)
      expect { collect }.to raise_error(ActiveRecord::InvalidForeignKey)
      expect(stored?("x")).to be(true)
    end

    it "never breaks a file, racing against uploads of the same content" do
      8.times do |i|
        Node.delete(new_file(ana, "x", name: "old#{i}").id)
        start_upload(ana, "x", name: "new#{i}")
        id = @upload_id
        age_chunks
        race(2) { |n| n.zero? ? described_class.new.perform : Uploads::Complete.call(user: User.find(ana.id), upload: Upload.find(id)) }
      end
      expect(VersionChunk.pluck(:chunk_sha).uniq - Chunk.available.pluck(:sha256)).to eq([])
      expect(stored?("x")).to be(true) if VersionChunk.exists?
    end
  end
end
