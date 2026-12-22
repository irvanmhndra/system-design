# "What changed since number N?" The whole sync protocol, from the server's side.
class ChangesController < ApplicationController
  def index
    cursor = Integer(params[:cursor] || 0, exception: false)
    raise AppError.new("invalid_cursor", "cursor must be a number from an earlier response", :unprocessable_content) if cursor.nil?

    rows = Change.where(user_id: current_user.id).where("seq > ?", cursor).order(:seq).limit(page_limit + 1).to_a
    has_more = rows.size > page_limit
    rows = rows.first(page_limit)

    # The node as it is now, not as it was at that change. Applying it twice, or
    # skipping steps in between, still ends at the right state.
    nodes = NodeView.list(current_user, Node.where(id: rows.map(&:node_id)).to_a).index_by { |node| node[:id] }
    render json: {
      changes: rows.map { |row| { seq: row.seq, kind: nodes[row.node_id] ? "upserted" : "removed", node_id: row.node_id, node: nodes[row.node_id] } },
      cursor: rows.last&.seq || cursor,
      has_more:
    }
  end
end
