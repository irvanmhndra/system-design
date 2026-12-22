module Uploads
  # Moves one uploaded chunk from staging to its shared place, chunks/<sha256>.
  # If someone else already stored the same content, nothing is copied: this is
  # where the space is saved. Safe to repeat.
  module Promote
    def self.call(upload, sha, size)
      Chunk.transaction do
        # Locks the row (new or not), so garbage collection can't be deleting
        # the object while we decide it's already there.
        Chunk.upsert({ sha256: sha, size:, touched_at: Time.current },
                     unique_by: :sha256, on_duplicate: Arel.sql("touched_at = excluded.touched_at, condemned_at = NULL"))
        key = Chunk.object_key(sha)
        # No bytes, no row. (A parallel complete may have cleaned up staging.)
        raise ActiveRecord::Rollback unless ObjectStore.exist?(key) || ObjectStore.copy(upload.staging_key(sha), key)

        UserChunk.insert_all([ { user_id: upload.user_id, chunk_sha: sha } ])
      end
    end
  end
end
