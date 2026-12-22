class SharesController < ApplicationController
  def index
    node = Access.node!(current_user, params[:id], needs: "owner")
    render json: { shares: node.shares.includes(:user).order(:id).map(&:summary) }
  end

  def update
    share = Sharing.put(owner: current_user, node_id: params[:id], handle: params[:handle], role: string_param(:role))
    render json: share.summary
  end

  def destroy
    Sharing.remove(owner: current_user, node_id: params[:id], handle: params[:handle])
    head :no_content
  end
end
