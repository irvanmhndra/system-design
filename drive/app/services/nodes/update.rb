# Rename and/or move. Either way it's one row, even for a folder with a million
# files in it: children point at the folder's id, not at its path.
module Nodes
  module Update
    def self.call(user:, node_id:, lock_version:, name: nil, parent_id: nil)
      node_id = Access.node!(user, node_id, needs: "editor").id
      DriveLock.write(node_id) do
        node = Access.node!(user, node_id, needs: "editor")
        raise AppError.new("root_folder", "the top folder can't be renamed or moved", :unprocessable_content) if node.root?
        if node.lock_version != lock_version
          raise AppError.new("stale_node", "it was renamed or moved since you loaded it; reload and try again", :conflict)
        end

        before = Access.audience(node.id)
        node.name = name if name
        move(user, node, parent_id) if parent_id
        node.validate!
        Node.ensure_name_free!(node.parent_id, node.name, except: node.id) if node.changed?
        node.save! # bumps lock_version

        # `before` too: after a move out of a shared folder, the people who just
        # lost it have to hear about it.
        Journal.record(node.id, before | Access.audience(node.id))
        node
      end
    end

    def self.move(user, node, parent_id)
      parent = Folder.find!(user, parent_id)
      if parent.owner_id != node.owner_id
        raise AppError.new("cross_drive_move", "moving between two people's drives isn't supported", :unprocessable_content)
      end
      Access.container!(user, node)
      if inside?(parent.id, node.id)
        raise AppError.new("move_into_itself", "a folder can't be moved into itself", :unprocessable_content)
      end

      node.parent_id = parent.id
    end
    private_class_method :move

    # Is `id` the folder `folder_id`, or anywhere below it?
    def self.inside?(id, folder_id)
      ancestors = Node.sanitize_sql_array([ "#{Access::WALK_UP} SELECT id FROM up", { ids: [ id ] } ])
      Node.uncached { Node.connection.select_values(ancestors) }.include?(folder_id)
    end
    private_class_method :inside?
  end
end
