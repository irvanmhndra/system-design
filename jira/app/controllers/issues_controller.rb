class IssuesController < ApplicationController
  # POST /v1/projects/:project_key/issues (optional Idempotency-Key header)
  # 201 for a new issue, 200 when the same request is replayed.
  def create
    require_writer!(project)
    attrs = params.permit(:title, :issue_type, :description, :priority, :assignee, :parent, :story_points).to_h.symbolize_keys
    params.require(:title)
    issue = Issues::Create.call(project:, actor: current_user, idempotency_key: idempotency_key, **attrs)
    render json: issue, status: issue.previously_new_record? ? :created : :ok
  end

  def show = render(json: issue)

  # PATCH /v1/issues/:issue_key {version, ...fields}
  def update
    require_writer!(issue.project)
    attrs = params.permit(*Issues::Update::FIELDS, :assignee, :parent).to_h
    render json: Issues::Update.call(issue:, actor: current_user, version: params.require(:version), attrs:)
  end

  # GET /v1/issues/:issue_key/transitions: where it can go from here.
  def transitions
    targets = Status.where(id: issue.project.workflow_transitions.where(from_status_id: issue.status_id).select(:to_status_id)).order(:position)
    render json: { transitions: targets.map(&:summary) }
  end

  # POST /v1/issues/:issue_key/transitions {to: "In Review"}
  def transition
    require_writer!(issue.project)
    render json: Issues::Transition.call(issue:, actor: current_user, to: params.require(:to))
  end

  # POST /v1/issues/:issue_key/rank {before: "ENG-3"} or {after: "ENG-3"}
  def rank
    require_writer!(issue.project)
    render json: Issues::MoveRank.call(issue:, before: params[:before], after: params[:after])
  end

  # GET /v1/issues/:issue_key/history
  def history
    events = issue.events.includes(:actor).order(:id).limit(page_limit)
    events = events.where(id: (params[:after_id].to_i + 1)..) if params[:after_id].present?
    render json: { events: }
  end

  def watch
    Watcher.add(issue, current_user)
    head :no_content
  end

  def unwatch
    issue.watchers.where(user: current_user).delete_all
    head :no_content
  end

  private

  def idempotency_key
    key = request.headers["Idempotency-Key"]
    return nil if key.nil?
    return key if key.length.between?(1, 255)

    raise AppError.new("invalid_idempotency_key", "Idempotency-Key must be 1 to 255 characters", :unprocessable_content)
  end
end
