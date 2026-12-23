# What each kind of task does. perform does the slow part (ffmpeg) and writes
# only files under names nobody reads. commit moves them into place and records
# the result, inside the transaction that marks the task done, after the
# fencing check: a worker that was frozen and lost its task fails that check, so
# its late files never replace the ones of the worker that took over. (The
# check guards only what comes after it: renaming in perform let a late worker
# overwrite segments that were already joined up.)
#
#   probe ──> thumbnail ─────────────────────────────┐
#     ├────> audio (the whole track) ────────────────┤
#     ├────> transcode 240p #0..n ──> package 240p ──┴──> publish (playable now)
#     ├────> transcode 480p #0..n ──> package 480p      (added when ready)
#     └────> transcode 720p #0..n ──> package 720p
#
# Video is cut into segments so that many workers encode one video at once.
# Audio isn't: encoded in pieces, the pieces overlap by a frame or two at every
# join, and that is a click you hear. It is one task, and the player gets it as
# a separate track (an HLS audio group), like YouTube's separate audio streams.
module Steps
  def self.for(task) = const_get(task.kind.camelize).new(task)

  class Base
    def initialize(task)
      @task = task
      @video = task.video
    end

    private

    attr_reader :task, :video

    def args = task.args
    def source = video.upload.source_path

    # Yields a name nobody reads for the file (or directory) that becomes path;
    # returns the move for commit. Removed again if the block fails.
    def scratch(path, directory: false)
      tmp = "#{path}.#{SecureRandom.hex(4)}.tmp"
      FileUtils.mkdir_p(directory ? tmp : File.dirname(tmp))
      yield tmp
      [ tmp, path ]
    rescue Exception # rubocop:disable Lint/RescueException -- also on Interrupt: no litter
      FileUtils.rm_rf(tmp)
      raise
    end

    # In commit: a reader sees the old file or the new one, never half of one.
    def place(moves)
      moves.each do |tmp, path|
        FileUtils.rm_rf(path) if File.directory?(tmp)
        File.rename(tmp, path)
      end
    end

    public

    # The moves of a result that never got placed (the task was lost).
    def discard(result)
      Array(result.is_a?(Hash) ? result["moves"] : nil).each { |tmp, _| FileUtils.rm_rf(tmp) }
    end
  end

  # Reads what the upload is, and plans the rest.
  class Probe < Base
    def perform(keep_going)
      json = JSON.parse(Ffmpeg.run("ffprobe", "-v", "error", *Media::INPUT, "-print_format", "json", "-show_format", "-show_streams", source, keep_going:))
      streams = json.fetch("streams", [])
      picture = streams.find { |s| s["codec_type"] == "video" && s.dig("disposition", "attached_pic") != 1 }
      raise TaskQueue::Permanent, "the file has no video in it" unless picture && picture["width"].to_i.positive?

      duration_ms = (Float(json.dig("format", "duration") || picture["duration"] || 0) * 1000).floor
      raise TaskQueue::Permanent, "the video is too short" if duration_ms < 500
      raise TaskQueue::Permanent, "the video is longer than #{Media.settings.max_duration_seconds / 60} minutes" if duration_ms > Media.settings.max_duration_seconds * 1000

      # Sound may go on after the last picture. Pieces without a picture can't be encoded.
      picture_ms = [ (Float(picture["duration"] || 0) * 1000).floor, duration_ms ].min
      picture_ms = duration_ms unless picture_ms.positive? # some containers don't say
      width, height = picture.values_at("width", "height")
      # Phones film lying down and add a note to turn it. ffmpeg turns it by itself, so
      # with the numbers as they are, everybody would be squashed.
      turned = Array(picture["side_data_list"]).filter_map { |data| data["rotation"] }.first.to_i % 180 != 0
      width, height = height, width if turned

      { "duration_ms" => duration_ms, "picture_ms" => picture_ms, "width" => width, "height" => height, "audio" => streams.any? { |s| s["codec_type"] == "audio" } }
    rescue Ffmpeg::Failed
      raise TaskQueue::Permanent, "the file isn't a video ffprobe can read"
    rescue JSON::ParserError, ArgumentError, TypeError
      raise TaskQueue::Permanent, "the file isn't a video ffprobe can read"
    end

    def commit(info)
      video.update!(duration_ms: info["duration_ms"], width: info["width"], height: info["height"], has_audio: info["audio"])
      # Never larger than the upload; the smallest always.
      chosen = Media.settings.renditions.select { |r| r.height <= info["height"] }.presence || [ Media.settings.renditions.first ]
      pieces = Media.segments(info["picture_ms"])

      thumbnail = add("thumbnail", priority: 0)
      before_publish = [ thumbnail ]
      if info["audio"]
        Rendition.create!(video:, kind: "audio", name: "audio", width: 0, height: 0, codecs: Rendition::AUDIO_CODEC)
        before_publish << add("audio", rendition: "audio", priority: 5)
      end
      packages = chosen.each_with_index.map do |rendition, rank|
        Rendition.create!(video:, name: rendition.name, height: rendition.height, width: even(info["width"] * rendition.height / info["height"].to_f),
                          codecs: Media.codecs(rendition))
        package = add("package", rendition: rendition.name, waits_for: pieces.size, args: { "segments" => pieces.size })
        # The smallest first: the video can be watched as soon as it is done.
        transcodes = Task.insert_all(pieces.each_with_index.map do |(start_ms, duration_ms), index|
          row(kind: "transcode", rendition: rendition.name, state: "ready", priority: 10 + rank * 10,
              args: { "index" => index, "start_ms" => start_ms, "duration_ms" => duration_ms })
        end, returning: %w[id])
        edge(package, transcodes.rows.map(&:first))
        package
      end
      publish = add("publish", waits_for: before_publish.size + 1)
      edge(publish, [ packages.first, *before_publish ].map(&:id))
    end

    private

    def even(value) = [ (value / 2).round * 2, 2 ].max

    def row(kind:, state:, rendition: nil, priority: 0, pending_deps: 0, args: {})
      { video_id: video.id, kind:, rendition:, state:, priority:, pending_deps:, args:, max_attempts: Media.settings.max_attempts,
        created_at: Time.current, updated_at: Time.current }
    end

    def add(kind, rendition: nil, priority: 0, waits_for: 0, args: {})
      Task.create!(row(kind:, rendition:, priority:, args:, state: waits_for.zero? ? "ready" : "waiting", pending_deps: waits_for))
    end

    def edge(task, prerequisites)
      TaskEdge.insert_all(prerequisites.map { |id| { task_id: task.id, depends_on_id: id } })
    end
  end

  # One segment of one rendition. Segments are encoded separately, by different
  # workers at the same time, and played one after the other: each starts with a
  # key frame, and its timestamps continue where the one before ended.
  #
  # No B-frames (-bf 0): with them, each segment's decode order starts a frame
  # before its first picture, so at every join two frames claim the same decode
  # time. Costs some 10% in size; whole-file encoders that cut at GOPs keep them.
  class Transcode < Base
    def perform(keep_going)
      rendition = Media.rendition(task.rendition)
      row = video.renditions.find_by!(name: task.rendition)
      seconds = ->(ms) { format("%.3f", ms / 1000.0) }
      move = scratch(row.segment_path(args["index"])) do |tmp|
        Ffmpeg.run(
          "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
          "-ss", seconds.(args["start_ms"]), *Media::INPUT, "-i", source, "-t", seconds.(args["duration_ms"]),
          "-map", "0:v:0", "-vf", "scale=#{row.width}:#{row.height}", "-pix_fmt", "yuv420p",
          "-c:v", "libx264", "-preset", Media.settings.preset, "-profile:v", "main", "-level", rendition.level,
          "-b:v", "#{rendition.kbps}k", "-maxrate", "#{rendition.kbps * 3 / 2}k", "-bufsize", "#{rendition.kbps * 2}k",
          "-force_key_frames", "expr:gte(t,n_forced*2)", "-sc_threshold", "0", "-bf", "0", "-an",
          "-output_ts_offset", seconds.(args["start_ms"]), "-muxdelay", "0", "-muxpreload", "0", "-f", "mpegts", tmp,
          keep_going:
        )
        raise Ffmpeg::Interrupted unless keep_going.call
      end
      { "bytes" => File.size(move.first), "moves" => [ move ] }
    end

    def commit(result)
      place(result["moves"])
      rendition = video.renditions.find_by!(name: task.rendition)
      Segment.upsert({ rendition_id: rendition.id, index: args["index"], start_ms: args["start_ms"], duration_ms: args["duration_ms"], bytes: result["bytes"] },
                     unique_by: %i[rendition_id index])
    end
  end

  # The whole audio track, cut into segments by ffmpeg's HLS muxer while it is
  # encoded, so that no join is encoded twice.
  class Audio < Base
    def perform(keep_going)
      rendition = video.renditions.find_by!(name: "audio")
      segments = nil
      move = scratch(rendition.dir, directory: true) do |tmp|
        segments = encode(tmp, keep_going)
      end
      { "segments" => segments, "moves" => [ move ] }
    end

    def commit(result)
      place(result["moves"])
      rendition = video.renditions.find_by!(name: "audio")
      rows = result["segments"].map { |segment| segment.merge("rendition_id" => rendition.id) }
      Segment.upsert_all(rows, unique_by: %i[rendition_id index])
      peak = rows.map { |s| s["bytes"] * 8000 / [ s["duration_ms"], 1 ].max }.max
      average = rows.sum { |s| s["bytes"] } * 8000 / [ rows.sum { |s| s["duration_ms"] }, 1 ].max
      rendition.update!(state: "ready", bandwidth: peak, average_bandwidth: average, ready_at: Time.current)
    end

    private

    def encode(tmp, keep_going)
      Ffmpeg.run(
        "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", *Media::INPUT, "-i", source,
        "-map", "0:a:0", "-vn", "-c:a", "aac", "-b:a", "128k", "-ac", "2", "-ar", "48000", "-muxdelay", "0", "-muxpreload", "0",
        "-f", "hls", "-hls_time", Media.settings.segment_seconds.to_s, "-hls_playlist_type", "vod",
        "-hls_segment_filename", File.join(tmp, "seg_%05d.ts"), File.join(tmp, "ffmpeg.m3u8"), keep_going:
      )
      start = 0
      segments = File.read(File.join(tmp, "ffmpeg.m3u8")).scan(/#EXTINF:([\d.]+),\s*\n(seg_(\d+)\.ts)/).map do |duration, name, index|
        ms = (Float(duration) * 1000).round
        { "index" => Integer(index, 10), "start_ms" => start, "duration_ms" => ms, "bytes" => File.size(File.join(tmp, name)) }.tap { start += ms }
      end
      raise "ffmpeg wrote no audio segments" if segments.empty?
      raise Ffmpeg::Interrupted unless keep_going.call

      FileUtils.rm_f(File.join(tmp, "ffmpeg.m3u8"))
      segments
    end
  end

  class Thumbnail < Base
    def perform(keep_going)
      at = format("%.3f", [ video.duration_ms * 0.1, 5000 ].min / 1000.0)
      move = scratch(File.join(Media.video_dir(video.id), "thumbnail.jpg")) do |tmp|
        Ffmpeg.run("ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-ss", at, *Media::INPUT, "-i", source,
                   "-frames:v", "1", "-vf", "scale=-2:360", "-q:v", "4", "-f", "image2", tmp, keep_going:)
      end
      { "moves" => [ move ] }
    end

    def commit(result) = place(result["moves"])
  end

  # All segments of a rendition are there: join them up and measure them for
  # the player. Players read the segments one after another as one stream.
  class Package < Base
    def perform(_keep_going)
      rendition = video.renditions.find_by!(name: task.rendition)
      segments = rendition.segments.order(:index).to_a
      raise "#{segments.size} of #{args['segments']} segments" unless segments.size == args["segments"]

      missing = segments.reject { |segment| File.size?(rendition.segment_path(segment.index)) == segment.bytes }
      raise "segments #{missing.map(&:index).join(', ')} are missing" if missing.any?

      # Same size as before: only the counters change.
      moves = []
      Mpegts.stitch(segments.map { |segment| rendition.segment_path(segment.index) }) do |path, bytes|
        moves << scratch(path) { |tmp| File.binwrite(tmp, bytes) }
      end

      bits = ->(segment) { segment.bytes * 8000 / [ segment.duration_ms, 1 ].max }
      total_ms = segments.sum(&:duration_ms)
      { "bandwidth" => segments.map(&bits).max, "average_bandwidth" => segments.sum(&:bytes) * 8000 / [ total_ms, 1 ].max, "moves" => moves }
    rescue StandardError
      discard("moves" => moves)
      raise
    end

    def commit(result)
      place(result["moves"])
      video.renditions.where(name: task.rendition, state: "pending")
           .update_all(state: "ready", bandwidth: result["bandwidth"], average_bandwidth: result["average_bandwidth"], ready_at: Time.current, updated_at: Time.current)
    end
  end

  class Publish < Base
    def perform(_keep_going) = {}

    def commit(_result)
      Video.where(id: video.id, state: "processing").update_all(state: "ready", published_at: Time.current, updated_at: Time.current)
    end
  end

  # After a delete. It waits a lease, so that tasks that were still running have
  # noticed they were cancelled before their files are removed.
  class Purge < Base
    def perform(_keep_going)
      FileUtils.rm_rf(Media.video_dir(video.id))
      FileUtils.rm_f(source)
      {}
    end

    def commit(_result) = nil
  end
end
