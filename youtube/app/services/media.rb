# Where videos live, and how they're encoded.
module Media
  Rendition = Data.define(:name, :height, :kbps, :level)

  # Main profile H.264 for every player; the level is the smallest that fits.
  RENDITIONS = [
    Rendition.new("240p", 240, 300, "3.0"),
    Rendition.new("360p", 360, 600, "3.0"),
    Rendition.new("480p", 480, 1000, "3.0"),
    Rendition.new("720p", 720, 2500, "3.1"),
    Rendition.new("1080p", 1080, 5000, "4.0")
  ].freeze
  LEVELS = { "3.0" => "1e", "3.1" => "1f", "4.0" => "28" }.freeze

  # What an upload may be, read by every ffmpeg and ffprobe that opens one.
  # ffmpeg reads hundreds of formats; some read other files (HLS and concat
  # playlists can point at the server's own files) and some turn text into
  # video (tty: ANSI art). Containers people film and edit in, nothing else.
  INPUT = [ "-format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,mpegts,flv" ].freeze

  Settings = Struct.new(:storage_dir, :segment_seconds, :renditions, :chunk_bytes, :max_upload_bytes, :max_duration_seconds,
                        :lease_seconds, :max_attempts, :retry_seconds, :url_seconds, :preset, :redis_url, :prefix,
                        :view_dedup_seconds, keyword_init: true)

  class << self
    attr_accessor :settings

    def redis = @redis ||= RedisClient.config(url: settings.redis_url).new_pool(size: Integer(ENV.fetch("REDIS_POOL", 20)), timeout: 2)
    def rendition(name) = settings.renditions.find { |rendition| rendition.name == name }
    def path(*parts) = File.join(settings.storage_dir, *parts.map(&:to_s))
    def video_dir(video_id) = path("videos", video_id)

    def codecs(rendition) = "avc1.4d40#{LEVELS.fetch(rendition.level)}"

    # Scratch files of workers that died before their commit (kill -9, a lost
    # machine): nobody else knows about them. None is written for longer than
    # ffmpeg may run, so older ones are litter.
    def sweep_scratch(older_than: 2 * Ffmpeg::TIMEOUT)
      litter = Dir.glob(path("videos", "*", "{,*/}*.tmp")).select { |file| File.mtime(file) < Time.now - older_than }
      litter.each { |file| FileUtils.rm_rf(file) }.size
    end

    # Equal pieces; a last piece under a second joins the one before it, because
    # a segment of a few frames is a waste of a request.
    def segments(duration_ms)
      step = settings.segment_seconds * 1000
      starts = (0...duration_ms).step(step).to_a
      starts.pop if starts.size > 1 && duration_ms - starts.last < 1000
      starts.each_with_index.map { |start, i| [ start, (starts[i + 1] || duration_ms) - start ] }
    end
  end
end
