# Adds a version to a file and makes it the current one. Used by uploads and by
# "restore version". Call inside DriveLock.write.
module AppendVersion
  # chunks: [[sha256, size], ...] in file order, all safe from garbage collection
  def self.call(node:, author:, chunks:)
    size = chunks.sum { |_, chunk_size| chunk_size }
    version = node.file_versions.create!(number: node.version + 1, size:, author:)
    rows = chunks.each_with_index.map { |(sha, _), position| { file_version_id: version.id, position:, chunk_sha: sha } }
    VersionChunk.insert_all!(rows) if rows.any?

    # SQL string, not update!: that would bump lock_version, and a new version
    # must not turn someone's rename into a conflict.
    Node.where(id: node.id).update_all([ "version = ?, size = ?, updated_at = now()", version.number, size ])
    Journal.record(node.id)
    Quota.charge!(node.owner_id, size)
    node.reload
    version
  end
end
