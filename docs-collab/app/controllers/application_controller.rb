class ApplicationController < ActionController::API
  wrap_parameters false

  before_action :authenticate!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }

  private

  attr_reader :current_user

  def authenticate!
    @current_user = User.from_token(request.headers["Authorization"].to_s.delete_prefix("Bearer "))
    render_error("unauthorized", "missing or invalid access token", :unauthorized) unless @current_user
  end

  # Not yours: 404, so nobody learns that it exists.
  def document = @document ||= Document.visible_to(current_user).find(params[:id])

  def need_role!(*roles)
    return if roles.include?(document.role_of(current_user))

    raise AppError.new("forbidden", "you need to be #{roles.join(" or ")}", :forbidden)
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
