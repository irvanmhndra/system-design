# Trashing a folder marks only the folder. What's inside is hidden because
# every read looks at the ancestors too (Access), so it's one row however big
# the folder is, and restoring brings everything back as it was.
module Nodes
  module Trash
    def self.call(user:, node_id:)
      node_id = Access.node!(user, node_id, needs: "editor").id
      DriveLock.write(node_id) do
        node = Access.node!(user, node_id, needs: "editor")
        raise AppError.new("root_folder", "the top folder can't be deleted", :unprocessable_content) if node.root?

        Access.container!(user, node)
        node.update!(trashed_at: Time.current)
        Journal.record(node.id)
      end
    end

    # Owner only. If the folder it was in is gone too, it goes to the top folder.
    def self.restore(user:, node_id:)
      node_id = user.nodes.where.not(trashed_at: nil).find(node_id).id
      DriveLock.write(node_id) do
        node = user.nodes.where.not(trashed_at: nil).find(node_id)
        parent_id = Access.of(user, [ node.parent_id ])[node.parent_id].trashed ? user.root.id : node.parent_id
        Node.ensure_name_free!(parent_id, node.name)
        node.update!(trashed_at: nil, parent_id:)
        Journal.record(node.id)
        node
      end
    end
  end
end
