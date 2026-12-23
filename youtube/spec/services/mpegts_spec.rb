require "rails_helper"

RSpec.describe Mpegts do
  def packet(pid, counter, payload: true) = [ 0x47, pid >> 8, pid & 0xff, (payload ? 0x10 : 0x20) | counter ].pack("C4") + ("\xff".b * 184)
  def counters(data) = data.bytes.each_slice(188).map { |p| [ ((p[1] & 0x1f) << 8) | p[2], p[3] & 0x0f ] }

  it "numbers each stream's counter on across segments, skipping packets without payload" do
    dir = Dir.mktmpdir
    paths = [ [ packet(256, 0), packet(257, 0), packet(256, 1, payload: false), packet(256, 1) ], [ packet(256, 0), packet(257, 0) ] ].each_with_index.map do |packets, i|
      File.join(dir, "seg_#{i}.ts").tap { |path| File.binwrite(path, packets.join) }
    end
    16.times { File.binwrite(paths[0], File.binread(paths[0]) + packet(257, 0)) } # 257 wraps around
    out = {}
    2.times { Mpegts.stitch(paths) { |path, bytes| File.binwrite(path, out[path] = bytes) } } # twice: the same
    expect(counters(out[paths[0]]).first(4)).to eq([ [ 256, 0 ], [ 257, 0 ], [ 256, 0 ], [ 256, 1 ] ])
    expect(counters(out[paths[1]])).to eq([ [ 256, 2 ], [ 257, 1 ] ])
  end

  it "refuses what isn't MPEG-TS" do
    path = File.join(Dir.mktmpdir, "x.ts")
    File.binwrite(path, "x" * 188)
    expect { Mpegts.stitch([ path ]) { } }.to raise_error(ArgumentError, /isn't MPEG-TS/)
  end
end
