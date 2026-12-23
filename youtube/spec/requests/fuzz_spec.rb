require "rails_helper"

# A bad network: chunks of random sizes, some sent twice, some at the wrong
# offset, some lost on the way back. Whatever happens, the file is the one sent.
RSpec.describe "Uploads on a bad network", type: :request do
  it "ends with exactly the file sent" do
    seed = ENV.fetch("SEED", Random.new_seed).to_i
    random = Random.new(seed)
    data = random.bytes(300_000)
    upload = user.uploads.create!(filename: "noise.bin", size: data.bytesize, sha256: Digest::SHA256.hexdigest(data), expires_at: 1.day.from_now)
    offset = 0 # what the client believes
    300.times do
      break if upload.reload.state != "uploading"

      at = random.rand < 0.2 ? random.rand(0..data.bytesize - 1) : offset
      chunk = data.byteslice(at, random.rand(1..40_000))
      begin
        UploadWriter.append(upload.reload, at, chunk)
        offset = at + chunk.bytesize unless random.rand < 0.2 # the answer got lost
      rescue UploadWriter::OffsetMismatch => e
        offset = e.offset
      end
      # A crash between the write and the commit leaves junk at the end of the part.
      File.open(upload.part_path, "ab") { |f| f.write(random.bytes(10)) } if random.rand < 0.1 && File.exist?(upload.part_path)
    end
    expect(upload.reload.state).to eq("complete"), "seed #{seed}"
    expect(File.binread(upload.source_path)).to eq(data), "seed #{seed}"
  end
end
