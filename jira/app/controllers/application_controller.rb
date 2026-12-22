class ApplicationController < ActionController::API
  before_action :authenticate!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActionController::ParameterMissing) { |e| render_error("invalid_body", e.message, :unprocessable_content) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }
  rescue_from(ActiveRecord::RecordInvalid) { |e| render_error("invalid", e.record.errors.full_messages.to_sentence, :unprocessable_content) }

  private

  attr_reader :current_user

  def authenticate!
    token = request.headers["Authorization"].to_s.delete_prefix("Bearer ")
    claims, = JWT.decode(token, Rails.configuration.x.jwt_secret, true,
                         algorithm: "HS256", iss: Rails.configuration.x.jwt_issuer, verify_iss: true)
    @current_user = User.find_by(id: claims["sub"]) or raise JWT::DecodeError
  rescue JWT::DecodeError
    render_error("unauthorized", "missing or invalid access token", :unauthorized)
  end

  # Membership IS the visibility check: a project you aren't in, or one in
  # another organization, looks exactly like one that doesn't exist.
  def project
    @project ||= current_user.projects.find_by!(key: params[:project_key].to_s.upcase)
  end

  def issue
    @issue ||= Issues::Finder.visible(current_user, params[:issue_key])
  end

  def require_writer!(target_project)
    return if %w[admin member].include?(target_project.role_of(current_user))

    raise AppError.new("forbidden", "viewers can't change anything in this project", :forbidden)
  end

  def require_admin!(target_project)
    return if target_project.role_of(current_user) == "admin"

    raise AppError.new("forbidden", "only a project admin can do this", :forbidden)
  end

  # ?limit=&after_id= for append-only lists (comments, history, notifications).
  def page_limit = (params[:limit].presence || 50).to_i.clamp(1, 100)

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
