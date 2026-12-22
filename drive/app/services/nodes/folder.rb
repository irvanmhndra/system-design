module Nodes
  module Folder
    # A folder this user can put things in.
    def self.find!(user, id)
      node = Access.node!(user, id, needs: "editor")
      return node if node.folder?

      raise AppError.new("not_a_folder", "the parent must be a folder", :unprocessable_content)
    end
  end
end
