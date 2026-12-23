# Writes a chunk of a resumable upload. The database says how many bytes are
# there; the file may have more (written before a crash, never committed), so
# every write starts by cutting the file back to that offset.
module UploadWriter
  class OffsetMismatch < StandardError
    attr_reader :offset

    def initialize(offset)
      @offset = offset
      super("the upload is at byte #{offset}")
    end
  end

  module_function

  def append(upload, offset, data)
    Upload.transaction do
      upload.lock! # two requests for the same upload take turns
      raise AppError.new("not_uploading", "this upload is #{upload.state}", :conflict) unless upload.state == "uploading"
      # A resent chunk (its answer was lost) lands here: ask where to go on.
      raise OffsetMismatch, upload.offset unless offset == upload.offset
      raise AppError.new("invalid", "the chunk goes past the size of the upload", :unprocessable_entity) if offset + data.bytesize > upload.size

      if write(upload, offset, data)
        upload.offset += data.bytesize
        finish(upload) if upload.offset == upload.size
      else
        upload.assign_attributes(state: "failed", error: "part_lost")
      end
      upload.save!
    end
    FileUtils.rm_f(upload.part_path) unless upload.state == "uploading" # after the commit
    upload
  end

  def write(upload, offset, data)
    FileUtils.mkdir_p(File.dirname(upload.part_path))
    File.open(upload.part_path, File::RDWR | File::CREAT, 0o600, binmode: true) do |file|
      return false if file.size < offset # the disk lost what was committed

      file.truncate(offset)
      file.seek(offset)
      file.write(data)
      file.fsync
    end
    true
  end

  # The last byte is there: check it is the file the client meant, then hand it
  # to processing. The source is a hard link, so the part stays usable for a
  # retry if this transaction fails.
  def finish(upload)
    unless Digest::SHA256.file(upload.part_path).hexdigest == upload.sha256
      upload.assign_attributes(state: "failed", error: "checksum_mismatch")
      return
    end

    FileUtils.mkdir_p(File.dirname(upload.source_path))
    FileUtils.rm_f(upload.source_path)
    File.link(upload.part_path, upload.source_path)
    title = upload.title.presence || File.basename(upload.filename, ".*").strip.presence || "Untitled"
    video = Video.create!(user: upload.user, upload:, title: title[0, 100], visibility: upload.visibility)
    Task.create!(video:, kind: "probe", state: "ready", max_attempts: Media.settings.max_attempts)
    upload.assign_attributes(state: "complete")
  end
end
