class SprintsController < ApplicationController
  def index
    render json: { sprints: project.sprints.order(:id) }
  end

  # POST /v1/projects/:project_key/sprints {name, goal}
  def create
    require_writer!(project)
    render json: project.sprints.create!(name: params.require(:name), goal: params[:goal]), status: :created
  end

  def start
    require_writer!(project)
    render json: Sprints::Start.call(sprint)
  end

  # POST .../complete {move_to_sprint_id}. Without it, unfinished issues go to the backlog.
  def complete
    require_writer!(project)
    move_to = params[:move_to_sprint_id].presence && project.sprints.find(params[:move_to_sprint_id])
    render json: Sprints::Complete.call(sprint:, actor: current_user, move_to:)
  end

  # POST .../issues {issue_keys: ["ENG-1", "ENG-2"]}
  def add_issues
    require_writer!(project)
    issues = Sprints::AssignIssues.call(project:, actor: current_user, sprint:, keys: params.require(:issue_keys))
    render json: { issues: issues.map(&:key) }
  end

  private

  def sprint = @sprint ||= project.sprints.find(params[:id])
end
