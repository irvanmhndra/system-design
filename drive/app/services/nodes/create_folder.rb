module Nodes
  module CreateFolder
    def self.call(user:, parent_id:, name:)
      parent = Access.node!(user, parent_id, needs: "editor")
      DriveLock.write(parent.id) do
        parent = Folder.find!(user, parent.id)
        folder = Node.new(owner_id: parent.owner_id, parent_id: parent.id, kind: "folder", name:)
        folder.validate!
        Node.ensure_name_free!(parent.id, folder.name)
        folder.save!
        Journal.record(folder.id)
        folder
      end
    end
  end
end
