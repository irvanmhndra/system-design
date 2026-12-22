class MeController < ApplicationController
  def show
    render json: current_user.summary.merge(organization: current_user.organization.name)
  end
end
