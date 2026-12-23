# MPEG-TS packets are 188 bytes. Each carries a 4-bit continuity counter per
# stream (PID) that goes up by one with every packet that has a payload; a reader
# that sees it jump thinks packets were lost and drops the frame they were in.
#
# Segments encoded one by one each start counting at 0, so every join looks
# like a loss. stitch renumbers the counters across a rendition's segments, in
# order, as if one muxer had written them all. It is idempotent: it numbers
# from the start each time, whatever the counters were.
module Mpegts
  PACKET = 188
  SYNC = 0x47
  NULL_PID = 0x1fff

  module_function

  # paths: the segments in playing order. Yields (path, bytes) for each rewritten segment.
  def stitch(paths)
    counters = Hash.new(-1)
    paths.each do |path|
      data = File.binread(path)
      raise ArgumentError, "#{File.basename(path)} isn't MPEG-TS" unless (data.bytesize % PACKET).zero? && data.getbyte(0) == SYNC

      (0...data.bytesize).step(PACKET) do |at|
        raise ArgumentError, "#{File.basename(path)} lost sync at byte #{at}" unless data.getbyte(at) == SYNC

        pid = ((data.getbyte(at + 1) & 0x1f) << 8) | data.getbyte(at + 2)
        flags = data.getbyte(at + 3)
        next if pid == NULL_PID

        if (flags & 0x10).zero? # no payload: repeats the counter of the packet before
          next if counters[pid].negative?
        else
          counters[pid] = (counters[pid] + 1) & 0x0f
        end
        data.setbyte(at + 3, (flags & 0xf0) | counters[pid])
      end
      yield path, data
    end
  end
end
