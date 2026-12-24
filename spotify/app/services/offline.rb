# Downloads for listening without a connection.
#
# A download is a licence (this device may play this track until a date) and
# a link to the file. The app keeps the file encrypted with a key it only
# uses while the licence is valid; that part is the app's and not shown here.
# What the server keeps is the licences, for two limits: 5 devices per
# listener, 10,000 tracks per device. Both are checked with the listener's
# row locked, so two phones downloading at once can't both take the last slot.
#
# The licence is also why late plays are fine: a play can be at most 30 days
# old (PlayIngest::MAX_AGE), because a device that was offline longer has
# nothing left that plays.
module Offline
  MAX_BATCH = 50
  # The download itself may take a while on a bad connection.
  DOWNLOAD_LINK = 6.hours
  DEVICE = /\A[A-Za-z0-9_-]{1,64}\z/

  module_function

  def download(user, device_id, track_ids, quality)
    device!(device_id)
    unless track_ids.is_a?(Array) && track_ids.size.between?(1, MAX_BATCH) && track_ids.all?(Integer)
      raise AppError.new("invalid", "track_ids must be a list of 1 to #{MAX_BATCH} ids", :unprocessable_entity)
    end

    ids = track_ids.uniq
    tracks = Track.where(id: ids).index_by(&:id)
    unknown = ids - tracks.keys
    raise AppError.new("unknown_track", "no such tracks: #{unknown.join(', ')}", :unprocessable_entity) if unknown.any?

    files = ids.to_h { |id| [ id, Audio.pick(tracks.fetch(id), quality) ] }
    now = Time.current
    User.transaction do
      user.lock!
      mine = OfflineLicense.active.where(user:)
      devices = mine.distinct.pluck(:device_id)
      if !devices.include?(device_id) && devices.size >= OfflineLicense::MAX_DEVICES
        raise AppError.new("too_many_devices", "downloads are on #{devices.size} devices already; remove one first", :conflict)
      end

      kept = mine.where(device_id:).where.not(track_id: ids).count
      if kept + ids.size > OfflineLicense::MAX_TRACKS
        raise AppError.new("too_many_tracks", "a device keeps at most #{OfflineLicense::MAX_TRACKS} tracks", :conflict)
      end

      # Expired licences of this device are gone: the app deleted their files.
      OfflineLicense.where(user:, device_id:).where(expires_at: ...now).delete_all
      OfflineLicense.upsert_all(
        ids.map { |id| { user_id: user.id, device_id:, track_id: id, expires_at: now + OfflineLicense::VALID_FOR, created_at: now, updated_at: now } },
        unique_by: %i[user_id device_id track_id], update_only: %i[expires_at]
      )
    end
    ids.map do |id|
      Audio.link(files.fetch(id), DOWNLOAD_LINK).merge(track_id: id, license_expires_at: (now + OfflineLicense::VALID_FOR).iso8601)
    end
  end

  # The app is online: every download on the device plays for 30 more days.
  # Ones that expired before it came back are gone and listed, so the app
  # deletes their files (a renewal can't bring them back: they would have
  # played after their date).
  def check_in(user, device_id)
    device!(device_id)
    now = Time.current
    User.transaction do
      expired = OfflineLicense.where(user:, device_id:).where(expires_at: ...now)
      removed = expired.order(:track_id).pluck(:track_id)
      expired.delete_all
      renewed = OfflineLicense.where(user:, device_id:).update_all(expires_at: now + OfflineLicense::VALID_FOR, updated_at: now)
      { renewed:, removed:, expires_at: (now + OfflineLicense::VALID_FOR).iso8601 }
    end
  end

  def remove(user, device_id, track_id = nil)
    device!(device_id)
    scope = OfflineLicense.where(user:, device_id:)
    scope = scope.where(track_id:) if track_id
    scope.delete_all
  end

  def device!(device_id)
    return if device_id.is_a?(String) && device_id.match?(DEVICE)

    raise AppError.new("invalid", "device id is 1 to 64 letters, digits, - or _", :unprocessable_entity)
  end
end
