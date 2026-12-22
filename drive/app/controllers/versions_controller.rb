class VersionsController < ApplicationController
  def index
    versions = file.file_versions.includes(:author).order(number: :desc).limit(page_limit)
    render json: { versions: versions.map(&:summary) }
  end

  # A download: the list of chunks and where to fetch each one. The client gets
  # them straight from the store, in parallel, and can skip those it has.
  def content
    version = file.file_versions.find_by!(number: params[:version] || file.version)
    sizes = version.version_chunks.joins(:chunk).pluck(:position, :chunk_sha, "chunks.size")
    render json: {
      node_id: file.id, version: version.number, size: version.size,
      chunks: sizes.map { |position, sha256, size| { position:, sha256:, size:, url: ObjectStore.presign_get(Chunk.object_key(sha256)) } }
    }
  end

  # Adds a new version with the old one's chunks. History is never rewritten,
  # and no file content is copied.
  def restore
    file = Access.node!(current_user, params[:id], needs: "editor")
    DriveLock.write(file.id) do
      file = Access.node!(current_user, file.id, needs: "editor")
      old = file.file_versions.find_by!(number: params[:number])
      chunks = old.version_chunks.joins(:chunk).pluck(:chunk_sha, "chunks.size")
      AppendVersion.call(node: file, author: current_user, chunks:)
    end
    render_node file.reload
  end

  private

  def file
    @file ||= Access.node!(current_user, params[:id]).tap do |node|
      raise AppError.new("not_a_file", "folders have no content", :unprocessable_content) unless node.file?
    end
  end
end
