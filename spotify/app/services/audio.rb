require "open3"

# Where a track's encoded files are, and links to fetch them.
#
# This is the thin version of what the YouTube and Netflix apps do in depth:
# files in object storage, signed links an edge server can check with nothing
# but a secret, and Range requests so a player can start in the middle and a
# download can resume. Audio is small (a 3-minute track at 160 kbps is 3.6
# MB), so one file per quality is enough: no segments, no manifest.
module Audio
  QUALITIES = { "low" => 96, "normal" => 160, "high" => 320 }.freeze
  # Long enough to buffer the next track while this one plays, and to resume
  # after a pause; short enough that a shared link soon stops working.
  STREAM_LINK = 1.hour

  module_function

  def root = Pathname(ENV.fetch("AUDIO_DIR", Rails.root.join("storage/audio").to_s))
  def path(key) = root.join(key)

  # Stores encoded bytes for a track at one quality. The key has a random
  # part, so a file is never changed in place and caches may keep it forever.
  def store!(track, kbps, bytes)
    key = "#{track.id}/#{kbps}-#{SecureRandom.hex(4)}.opus"
    path(key).dirname.mkpath
    File.binwrite(path(key), bytes)
    AudioFile.upsert({ track_id: track.id, kbps:, bytes: bytes.bytesize, key: }, unique_by: %i[track_id kbps])
    # The file it replaces stays: links to it are out there (see sweep!).
    key
  end

  # Deletes files no row points at any more, once no link to them can still
  # be valid. Deleting a replaced file at once would stop whoever is playing
  # it, and fail downloads that started a minute ago.
  def sweep!(now: Time.current)
    keep = AudioFile.pluck(:key).to_set
    oldest = now - [ STREAM_LINK, Offline::DOWNLOAD_LINK ].max
    Dir.glob(root.join("*/*.opus").to_s).count do |file|
      key = Pathname(file).relative_path_from(root).to_s
      next false if keep.include?(key) || File.mtime(file) > oldest

      File.delete(file)
      true
    end
  end

  # A tone at every quality, standing in for the label's master. The seeds
  # make it shorter than the track to save disk; 35 s still passes the 30 s rule.
  def encode_tone!(track, seconds: track.duration_ms / 1000.0, hz: 220 + (track.id % 24) * 20)
    QUALITIES.each_value do |kbps|
      out, status = Open3.capture2(
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
        "-i", "sine=frequency=#{hz}:duration=#{seconds}",
        # Stereo, as music is: Opus allows at most 256 kbps per channel.
        "-ac", "2", "-c:a", "libopus", "-b:a", "#{kbps}k", "-f", "ogg", "pipe:1", binmode: true
      )
      raise "ffmpeg failed for track #{track.id}" unless status.success?

      store!(track, kbps, out)
    end
  end

  # The file to play: the quality asked for, or the best one below it.
  def pick(track, quality)
    kbps = QUALITIES.fetch(quality) { raise AppError.new("invalid", "quality is one of #{QUALITIES.keys.join(', ')}", :unprocessable_entity) }
    AudioFile.where(track_id: track.id, kbps: ..kbps).order(kbps: :desc).first ||
      raise(AppError.new("no_audio", "this track has no audio yet", :not_found))
  end

  def link(file, valid_for = STREAM_LINK)
    expires = (Time.current + valid_for).to_i
    { url: "/audio/#{file.key}?exp=#{expires}&sig=#{sign(file.key, expires)}", kbps: file.kbps, bytes: file.bytes,
      expires_at: Time.zone.at(expires).iso8601 }
  end

  def secret = Rails.application.key_generator.generate_key("audio links", 32)

  def sign(key, expires) = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{key}:#{expires}")[0, 32]

  def valid?(key, expires, signature)
    return false unless expires.is_a?(String) && expires.match?(/\A\d{1,12}\z/) && signature.is_a?(String)
    return false if expires.to_i < Time.current.to_i

    ActiveSupport::SecurityUtils.secure_compare(sign(key, expires.to_i), signature)
  end
end
