# HLS playlists, written from the database for each request, so that every
# link in them carries the signature the player came with.
module Playlist
  module_function

  # One line per rendition that is ready; the player picks by bandwidth and
  # switches as the connection changes.
  # The audio track is a group that every video rendition refers to; a
  # rendition's bandwidth is its video plus the audio.
  def master(renditions, query)
    audio = renditions.find { |r| r.kind == "audio" }
    lines = [ "#EXTM3U", "#EXT-X-VERSION:4", "#EXT-X-INDEPENDENT-SEGMENTS" ]
    lines << %(#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Main",DEFAULT=YES,AUTOSELECT=YES,URI="audio/index.m3u8?#{query}") if audio
    renditions.select { |r| r.kind == "video" }.each do |r|
      codecs = [ r.codecs, audio&.codecs ].compact.join(",")
      attributes = [ "BANDWIDTH=#{r.bandwidth + audio&.bandwidth.to_i}", "AVERAGE-BANDWIDTH=#{r.average_bandwidth + audio&.average_bandwidth.to_i}",
                     "RESOLUTION=#{r.width}x#{r.height}", %(CODECS="#{codecs}"), (%(AUDIO="audio") if audio) ]
      lines << "#EXT-X-STREAM-INF:#{attributes.compact.join(',')}"
      lines << "#{r.name}/index.m3u8?#{query}"
    end
    lines.join("\n") + "\n"
  end

  def media(segments, query)
    target = (segments.map(&:duration_ms).max.to_i / 1000.0).ceil
    lines = [ "#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:#{target}", "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD" ]
    segments.each do |segment|
      lines << format("#EXTINF:%.3f,", segment.duration_ms / 1000.0)
      lines << format("seg_%05d.ts?%s", segment.index, query)
    end
    (lines << "#EXT-X-ENDLIST").join("\n") + "\n"
  end
end
