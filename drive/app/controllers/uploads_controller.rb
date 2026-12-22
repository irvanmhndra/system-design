class UploadsController < ApplicationController
  def create
    upload, created = Uploads::Create.call(
      user: current_user, chunks: params[:chunks], parent_id: params[:parent_id], name: string_param(:name),
      node_id: params[:node_id], base_version: params[:base_version], on_conflict:, idempotency_key:
    )
    render json: summary(upload), status: created ? :created : :ok
  end

  # How an interrupted upload continues: only what's still missing, with fresh URLs.
  def show = render(json: summary(upload))

  def complete
    result, created = Uploads::Complete.call(user: current_user, upload:)
    render json: summary(result), status: created ? :created : :ok
  end

  private

  def upload = @upload ||= Upload.find_by!(id: params[:id], user_id: current_user.id)

  def summary(upload)
    status = upload.expired? ? "expired" : upload.status
    missing = status == "pending" ? upload.missing : []
    {
      id: upload.id, status:, expires_at: upload.expires_at,
      missing: missing.map do |chunk|
        sha, size = chunk.values_at("sha256", "size")
        { sha256: sha, size:, url: ObjectStore.presign_put(upload.staging_key(sha), sha:, size:) }
      end,
      node: (NodeView.one(current_user, upload.file_version.node) if upload.file_version)
    }
  end

  def on_conflict
    value = params[:on_conflict] || "fail"
    return value if %w[fail copy].include?(value)

    raise AppError.new("invalid_on_conflict", "on_conflict must be fail or copy", :unprocessable_content)
  end

  def idempotency_key
    key = request.headers["Idempotency-Key"]
    return key if key.nil? || key.length.between?(1, 255)

    raise AppError.new("invalid_idempotency_key", "Idempotency-Key must be 1 to 255 characters", :unprocessable_content)
  end
end
