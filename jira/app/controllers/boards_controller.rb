class BoardsController < ApplicationController
  # GET /v1/projects/:project_key/board?sprint_id=. Default: the active sprint.
  def show
    sprint = if params[:sprint_id].present?
      project.sprints.find(params[:sprint_id])
    else
      project.sprints.find_by(state: "active")
    end
    render json: Board.call(project, sprint)
  end
end
