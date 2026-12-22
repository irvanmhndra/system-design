class MeController < ApplicationController
  # changes_cursor: a new device reads this first, then lists its folders, then
  # follows /v1/changes from here. The other way round it would miss whatever
  # changed while it was listing.
  def show
    render json: current_user.summary.merge(
      root_id: current_user.root.id, used_bytes: current_user.used_bytes,
      quota_bytes: current_user.quota_bytes, changes_cursor: current_user.change_seq
    )
  end
end
