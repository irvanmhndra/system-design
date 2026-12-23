# Small and fast: two renditions, 1-second segments, the quickest x264 preset,
# and test videos made by ffmpeg itself (a test pattern with a tone).
module TestVideos
  DIR = Rails.root.join("tmp/fixtures")

  def self.make(name, *args)
    path = DIR.join(name)
    return path.to_s if path.exist?

    FileUtils.mkdir_p(DIR)
    system("ffmpeg", "-nostdin", "-loglevel", "error", "-y", *args, path.to_s, exception: true)
    path.to_s
  end

  def self.with_audio = make("spec-audio.mp4", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                             "-t", "3", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest")
  def self.silent = make("spec-silent.mp4", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=24", "-t", "2", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p")

  # As phones film upright: the picture lies on its side, with a note to turn it.
  def self.upright = make("spec-upright.mp4", "-display_rotation", "90", "-i", silent, "-c", "copy")
  # The music goes on after the last picture.
  def self.long_music = make("spec-music.mp4", "-f", "lavfi", "-t", "2", "-i", "testsrc2=size=320x240:rate=24", "-f", "lavfi", "-t", "5", "-i", "sine=frequency=440:sample_rate=48000",
                             "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac")
end

RSpec.configure do |config|
  config.before(:suite) do
    Media.settings.renditions = Media::RENDITIONS.select { |r| %w[240p 360p].include?(r.name) }
    Media.settings.segment_seconds = 1
    Media.settings.preset = "ultrafast"
    Media.settings.retry_seconds = 0
    Media.settings.storage_dir = Rails.root.join("tmp/storage", ActiveRecord::Base.connection_db_config.database).to_s
    TestVideos.with_audio
    TestVideos.silent
  end

  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE users, uploads, videos, renditions, segments, tasks, task_edges, view_flushes RESTART IDENTITY CASCADE")
    cursor = "0"
    loop do
      cursor, keys = Media.redis.call("SCAN", cursor, "MATCH", "#{Media.settings.prefix}*", "COUNT", 1000)
      Media.redis.call("DEL", *keys) if keys.any?
      break if cursor == "0"
    end
    FileUtils.rm_rf(Media.settings.storage_dir)
  end
end
