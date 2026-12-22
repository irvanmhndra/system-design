# Nodes as JSON, from one user's point of view.
module NodeView
  # Skips nodes the user can't see (or that are in the trash, unless asked).
  def self.list(user, nodes, trashed: false)
    access = Access.of(user, nodes.map(&:id))
    nodes.filter_map do |node|
      entry = access[node.id]
      next if entry.nil? || (entry.trashed && !trashed)

      {
        id: node.id, parent_id: (node.parent_id if entry.parent_visible), kind: node.kind, name: node.name,
        version: node.version, size: node.size, lock_version: node.lock_version, role: entry.role,
        updated_at: node.updated_at, trashed_at: node.trashed_at
      }
    end
  end

  def self.one(user, node) = list(user, [ node ], trashed: true).first
end
