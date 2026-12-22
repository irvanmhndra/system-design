class BacklogController < ApplicationController
  # GET /v1/projects/:project_key/backlog?limit=&after_rank=
  # Unplanned, unfinished issues in rank order. Paged by rank: the (project_id,
  # rank) unique constraint is the index that serves this.
  def show
    open_statuses = project.statuses.where.not(category: "done").select(:id)
    issues = project.issues.where(sprint_id: nil, status_id: open_statuses).with_details.order(:rank).limit(page_limit + 1)
    issues = issues.where("issues.rank > ?", params[:after_rank]) if params[:after_rank].present?

    rows = issues.to_a
    page = rows.first(page_limit)
    render json: { issues: page, next_after_rank: rows.size > page_limit ? page.last.rank : nil }
  end

  # POST /v1/projects/:project_key/backlog {issue_keys}: take issues out of their sprint.
  def create
    require_writer!(project)
    issues = Sprints::AssignIssues.call(project:, actor: current_user, sprint: nil, keys: params.require(:issue_keys))
    render json: { issues: issues.map(&:key) }
  end
end
