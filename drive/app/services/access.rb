# Who may do what. A share on a folder covers everything below it, so a node's
# role is the best one found on the way up to the root.
#
# Nothing is copied down the tree: sharing a folder with 100,000 files writes
# one row, and moving a file changes who sees it with no extra work. The price
# is this walk on every read, as many steps as the tree is deep.
class Access
  RANK = { "viewer" => 1, "editor" => 2, "owner" => 3 }.freeze

  # parent_visible: false for the top item someone shared with you
  Entry = Data.define(:role, :trashed, :parent_visible) do
    def allows?(needed) = RANK.fetch(role) >= RANK.fetch(needed)
  end

  WALK_UP = <<~SQL.squish
    WITH RECURSIVE up AS (
      SELECT id AS start_id, id, parent_id, owner_id, trashed_at, 0 AS steps FROM nodes WHERE id IN (:ids)
      UNION ALL
      SELECT up.start_id, n.id, n.parent_id, n.owner_id, n.trashed_at, up.steps + 1
      FROM nodes n JOIN up ON n.id = up.parent_id
    )
  SQL

  class << self
    # {node_id => Entry}, one query for the whole list. No access = not in it.
    def of(user, ids)
      return {} if ids.empty?

      rows = query(<<~SQL, ids:, user_id: user.id)
        #{WALK_UP}
        SELECT up.start_id,
               bool_or(up.owner_id = :user_id) AS owner,
               bool_or(s.role = 'editor') AS editor,
               bool_or(s.role IS NOT NULL) AS shared,
               bool_or(s.role IS NOT NULL AND up.steps > 0) AS shared_above,
               bool_or(up.trashed_at IS NOT NULL) AS trashed
        FROM up LEFT JOIN shares s ON s.node_id = up.id AND s.user_id = :user_id
        GROUP BY up.start_id
      SQL
      rows.filter_map do |row|
        role = if row["owner"] then "owner" elsif row["editor"] then "editor" elsif row["shared"] then "viewer" end
        next unless role

        [ row["start_id"], Entry.new(role:, trashed: row["trashed"], parent_visible: row["owner"] || row["shared_above"]) ]
      end.to_h
    end

    # The node, or 404. Someone else's node, a trashed one and one that never
    # existed all look the same. 403 only if you can already see it.
    def node!(user, id, needs: "viewer")
      id = user.root.id if id == "root"
      id = Integer(id.to_s, 10, exception: false) or raise ActiveRecord::RecordNotFound
      entry = of(user, [ id ])[id]
      raise ActiveRecord::RecordNotFound if entry.nil? || entry.trashed
      raise AppError.new("forbidden", "you need to be #{needs} to do this", :forbidden) unless entry.allows?(needs)

      Node.find(id)
    end

    # Taking an item out of its folder (move, delete) changes the folder, so it
    # takes edit rights there. Being given just this one item isn't enough.
    def container!(user, node)
      return if of(user, [ node.parent_id ])[node.parent_id]&.allows?("editor")

      raise AppError.new("forbidden", "you need to be editor of the folder it's in", :forbidden)
    end

    # Everyone who can see the node: the owner, plus shares on it or above it.
    def audience(node_id)
      query(<<~SQL, ids: [ node_id ]).map { |row| row["user_id"] }
        #{WALK_UP}
        SELECT owner_id AS user_id FROM up UNION SELECT s.user_id FROM up JOIN shares s ON s.node_id = up.id
      SQL
    end

    private

    # uncached: we ask again after taking locks and need the new answer.
    def query(sql, **binds)
      Node.uncached { Node.connection.select_all(Node.sanitize_sql_array([ sql, binds ])).to_a }
    end
  end
end
