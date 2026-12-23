# Resumable uploads (the idea of tus.io): create the upload, then send the bytes
# in chunks, each at the offset the server has. After a broken connection, ask
# for the offset (HEAD) and go on from there; nothing is sent twice.
class UploadsController < ApplicationController
  rescue_from(UploadWriter::OffsetMismatch) do |e|
    response.headers["Upload-Offset"] = e.offset.to_s
    render_error("offset_mismatch", "#{e.message}; send from there", :conflict)
  end

  def create
    size = params[:size]
    invalid!("size must be a whole number of bytes") unless size.is_a?(Integer) && size.positive?
    raise AppError.new("too_large", "at most #{Media.settings.max_upload_bytes} bytes", :content_too_large) if size > Media.settings.max_upload_bytes

    sha256 = params[:sha256]
    invalid!("sha256 must be the file's SHA-256 in hex") unless sha256.is_a?(String) && sha256.match?(/\A\h{64}\z/)
    visibility = params.fetch(:visibility, "private")
    invalid!("visibility must be one of #{Video::VISIBILITIES.join(', ')}") unless Video::VISIBILITIES.include?(visibility)

    upload = current_user.uploads.create!(
      filename: string_param(:filename, max: 255, required: true), title: string_param(:title, max: 100),
      size:, sha256: sha256.downcase, visibility:, expires_at: 1.day.from_now
    )
    response.headers["Location"] = "/v1/uploads/#{upload.id}"
    render json: view(upload), status: :created
  end

  def show = render(json: view(find))

  def offset
    upload = find
    response.headers["Upload-Offset"] = upload.offset.to_s
    response.headers["Upload-Length"] = upload.size.to_s
    head :no_content
  end

  # PATCH with the header Upload-Offset and the bytes as the body.
  def append
    upload = find
    offset = request.headers["Upload-Offset"].to_s
    invalid!("Upload-Offset must be the byte to start at") unless offset.match?(/\A\d{1,15}\z/)

    # Read before taking the lock: a slow client mustn't hold it.
    data = request.body.read(Media.settings.chunk_bytes + 1).to_s
    invalid!("the chunk is empty") if data.empty?
    raise AppError.new("too_large", "a chunk is at most #{Media.settings.chunk_bytes} bytes", :content_too_large) if data.bytesize > Media.settings.chunk_bytes

    upload = UploadWriter.append(upload, offset.to_i, data)
    case upload.error
    when "checksum_mismatch" then render_error("checksum_mismatch", "the file doesn't match its SHA-256; start a new upload", :unprocessable_entity)
    when "part_lost" then render_error("upload_lost", "the stored part was lost; start a new upload", :conflict)
    else
      response.headers["Upload-Offset"] = upload.offset.to_s
      render json: view(upload)
    end
  end

  def destroy
    upload = find
    Upload.transaction do
      upload.lock!
      raise AppError.new("not_uploading", "this upload is #{upload.state}", :conflict) unless upload.state == "uploading"

      upload.update!(state: "aborted")
    end
    FileUtils.rm_f(upload.part_path)
    head :no_content
  end

  private

  def find = current_user.uploads.find(params[:id]) # someone else's: 404

  def view(upload)
    { id: upload.id, filename: upload.filename, size: upload.size, offset: upload.offset, state: upload.state,
      chunk_bytes: Media.settings.chunk_bytes, video_id: upload.video&.id, expires_at: upload.expires_at.iso8601 }
  end
end
