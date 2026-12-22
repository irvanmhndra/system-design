# Writes "this node changed" to the journal of everyone it concerns. Devices
# ask for "everything after number N" (GET /v1/changes).
#
# Numbers come from a counter on the user row, not from a sequence. With a
# sequence, transaction A can take 10, B take 11, and B commit first. A device
# reads up to 11, remembers 11, and never sees 10. The row lock makes number
# order and commit order the same.
module Journal
  # Call inside DriveLock.write, in the same transaction as the change.
  # An entry only says which node to look at. What happened to it (changed, or
  # gone for this user) is worked out when it's read, from the current state.
  def self.record(node_id, user_ids = Access.audience(node_id))
    # - ORDER BY id: two writers that share two users lock them in the same
    #   order, so they can't deadlock.
    # - NO KEY UPDATE, not UPDATE: inserting a row that points at a user already
    #   holds KEY SHARE on it. Two transactions holding that and both asking for
    #   a full UPDATE lock would deadlock too.
    users = User.where(id: user_ids).order(:id).lock("FOR NO KEY UPDATE").pluck(:id, :change_seq)
    User.where(id: user_ids).update_all("change_seq = change_seq + 1")
    now = Time.current
    Change.insert_all!(users.map { |id, seq| { user_id: id, seq: seq + 1, node_id:, created_at: now } })
  end
end
