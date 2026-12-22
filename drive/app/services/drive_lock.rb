# One writer at a time per drive. Every change to a tree runs in here, holding
# a lock on that drive's root row until COMMIT.
#
# Why so coarse, instead of locking just the nodes involved?
# - Moving A into B while someone moves B into A: each looks fine alone, and
#   together they cut a loop out of the tree. No single-node lock sees that.
# - Sharing a folder while a file in it changes: the change could miss the new
#   person's journal, and their device would never hear about it.
#
# Drives don't block each other, reads don't wait, and bytes were uploaded
# before we got here, so the lock is held for milliseconds.
#
# Lock order, everywhere: drive -> upload -> chunks -> users.
module DriveLock
  def self.write(node_id)
    owner_id = Node.where(id: node_id).pick(:owner_id) or raise ActiveRecord::RecordNotFound
    Node.transaction do
      Node.where(owner_id:, parent_id: nil).lock("FOR NO KEY UPDATE").pick(:id)
      Node.connection.clear_query_cache # anything read before the lock may be stale
      yield
    end
  end
end
