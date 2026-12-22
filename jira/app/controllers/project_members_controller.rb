class ProjectMembersController < ApplicationController
  def index
    render json: { members: project.project_members.includes(:user).order(:id) }
  end

  # POST /v1/projects/:key/members {handle, role}. Adds or changes a member.
  def create
    require_admin!(project)
    # Looked up inside the caller's organization: other tenants' users don't exist here.
    user = current_user.organization.users.find_by(handle: params.require(:handle)) or
      raise AppError.new("invalid_member", "no such user in this organization", :unprocessable_content)

    member = project.project_members.find_or_initialize_by(user:)
    member.update!(role: params.fetch(:role, "member"))
    render json: member, status: :created
  end
end
