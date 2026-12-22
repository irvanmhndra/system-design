# Deletes chunks that no version uses. The danger is deleting one that an
# upload is about to use, so it takes two steps:
#
# 1. condemn: mark unused chunks. From then on uploads treat them as not there.
# 2. sweep:   delete the row and the object, in one transaction.
#
# A crash in the middle of step 2 rolls back to a condemned row, never to a
# chunk that looks fine and has no bytes behind it. The next run finishes it.
class CollectGarbageJob
  include Sidekiq::Job
  sidekiq_options queue: "low", retry: 3

  BATCH = 500
  GRACE = Upload::TTL * 2 # longer than any open upload

  def perform
    after = ""
    after = condemn(after) while after
    nil while sweep.positive?
  end

  private

  # Returns where to continue, or nil at the end.
  def condemn(after)
    Chunk.transaction do
      shas = Chunk.available.where(touched_at: ...GRACE.ago).where("sha256 > ?", after)
                  .order(:sha256).limit(BATCH).lock("FOR UPDATE SKIP LOCKED").pluck(:sha256)
      # A second statement on purpose. The one above decided what to look at
      # before it got the locks; a version saved in between is only visible to
      # a statement that starts after.
      Chunk.where(sha256: shas).where.not(sha256: VersionChunk.where(chunk_sha: shas).select(:chunk_sha))
           .update_all([ "condemned_at = ?", Time.current ])
      shas.last
    end
  end

  def sweep
    Chunk.transaction do
      shas = Chunk.where.not(condemned_at: nil).order(:sha256).limit(BATCH).lock("FOR UPDATE SKIP LOCKED").pluck(:sha256)
      # Rows first: if a version still used one, its foreign key would stop us
      # here, while the bytes still exist.
      Chunk.where(sha256: shas).delete_all.tap do
        shas.each { |sha| ObjectStore.delete(Chunk.object_key(sha)) }
      end
    end
  end
end
