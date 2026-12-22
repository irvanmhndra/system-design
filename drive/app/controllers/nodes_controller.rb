class NodesController < ApplicationController
  def show = render_node(Access.node!(current_user, params[:id]))

  # Pages by name, not OFFSET: page 500 costs the same as page 1, and files
  # added meanwhile don't shift the pages.
  def children
    folder = Access.node!(current_user, params[:id])
    scope = Node.live.where(parent_id: folder.id).order(Arel.sql("lower(name)"))
    scope = scope.where("lower(name) > lower(?)", string_param(:after)) if params[:after].present?
    nodes = scope.limit(page_limit + 1).to_a
    page = nodes.first(page_limit)
    render json: { nodes: NodeView.list(current_user, page), next_after: (page.last.name if nodes.size > page_limit) }
  end

  def create_folder
    render_node Nodes::CreateFolder.call(user: current_user, parent_id: params[:parent_id] || "root", name: string_param(:name)), status: :created
  end

  def update
    unless params[:lock_version].is_a?(Integer)
      raise AppError.new("lock_version_required", "send the lock_version you loaded", :unprocessable_content)
    end

    render_node Nodes::Update.call(user: current_user, node_id: params[:id], lock_version: params[:lock_version],
                                   name: string_param(:name), parent_id: params[:parent_id])
  end

  def destroy
    Nodes::Trash.call(user: current_user, node_id: params[:id])
    head :no_content
  end

  def restore = render_node(Nodes::Trash.restore(user: current_user, node_id: params[:id]))

  def trash
    nodes = current_user.nodes.where.not(trashed_at: nil).order(trashed_at: :desc, id: :desc).limit(page_limit).to_a
    render json: { nodes: NodeView.list(current_user, nodes, trashed: true) }
  end

  # The top items other people shared with you.
  def shared
    nodes = Node.where(id: Share.where(user_id: current_user.id).select(:node_id)).order(:id).limit(page_limit).to_a
    render json: { nodes: NodeView.list(current_user, nodes) }
  end
end
