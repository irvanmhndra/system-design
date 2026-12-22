# Deletes trash for good after 30 days and gives the owner the space back.
# Only database rows go here. CollectGarbageJob removes the chunks, if no other
# file uses them.
class PurgeTrashJob
  include Sidekiq::Job
  sidekiq_options queue: "low", retry: 3

  KEEP = 30.days

  def perform
    Node.where(trashed_at: ...KEEP.ago).pluck(:id).each { |id| purge(id) }
  end

  private

  def purge(id)
    DriveLock.write(id) do
      node = Node.find_by(id:, trashed_at: ...KEEP.ago) or next # restored in the meantime
      Quota.refund!(node.owner_id, stored_bytes(id))
      node.delete # foreign keys take everything below it along
    end
  rescue ActiveRecord::RecordNotFound
    # went together with a folder we just purged
  end

  def stored_bytes(id)
    Node.connection.select_value(Node.sanitize_sql_array([ <<~SQL.squish, id ]))
      WITH RECURSIVE down AS (
        SELECT id FROM nodes WHERE id = ?
        UNION ALL
        SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id
      )
      SELECT COALESCE(SUM(v.size), 0)::bigint FROM file_versions v JOIN down ON down.id = v.node_id
    SQL
  end
end
