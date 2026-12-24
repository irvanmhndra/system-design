require "rails_helper"

RSpec.describe Audio do
  it "encodes a tone at every quality with ffmpeg" do
    skip "ffmpeg is not installed" unless system("ffmpeg", "-version", out: File::NULL, err: File::NULL)

    song = track
    Audio.encode_tone!(song, seconds: 2)

    files = AudioFile.where(track: song).order(:kbps)
    expect(files.map(&:kbps)).to eq([ 96, 160, 320 ])
    expect(files.map(&:bytes)).to eq(files.map(&:bytes).sort)
    expect(File.binread(Audio.path(files.first.key), 4)).to eq("OggS")
  end
end
