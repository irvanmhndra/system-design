class ProjectsController < ApplicationController
  def index
    render json: { projects: current_user.projects.order(:key) }
  end

  # POST /v1/projects {key, name}
  def create
    created = Projects::Create.call(creator: current_user, key: params.require(:key), name: params.require(:name))
    render json: created, status: :created
  end

  # The project and its workflow.
  def show
    render json: project.as_json.merge(workflow: project.workflow_json)
  end
end
