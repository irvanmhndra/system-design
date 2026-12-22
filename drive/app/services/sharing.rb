# Only the owner shares, and only below the top folder.
module Sharing
  def self.put(owner:, node_id:, handle:, role:)
    write(owner, node_id) do |node|
      user = User.find_by!(handle:)
      raise AppError.new("own_item", "you already own this", :unprocessable_content) if user == owner

      share = node.shares.find_or_initialize_by(user:)
      share.update!(role:)
      Journal.record(node.id, [ user.id ])
      share
    end
  end

  def self.remove(owner:, node_id:, handle:)
    write(owner, node_id) do |node|
      share = node.shares.joins(:user).find_by!(users: { handle: })
      share.destroy!
      Journal.record(node.id, [ share.user_id ])
    end
  end

  def self.write(owner, node_id)
    node_id = Access.node!(owner, node_id, needs: "owner").id
    DriveLock.write(node_id) do
      node = Access.node!(owner, node_id, needs: "owner")
      raise AppError.new("root_folder", "share a folder inside your drive, not the drive", :unprocessable_content) if node.root?

      yield node
    end
  end
  private_class_method :write
end
