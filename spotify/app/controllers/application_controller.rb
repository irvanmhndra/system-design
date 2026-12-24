class ApplicationController < ActionController::API
  wrap_parameters false

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }
  rescue_from(ActionDispatch::Http::Parameters::ParseError) { render_error("invalid", "the body is not valid JSON", :bad_request) }

  private

  attr_reader :current_user

  def bearer = request.headers["Authorization"].to_s.delete_prefix("Bearer ")

  # Listeners: the app on a phone or a computer.
  def authenticate_listener!
    @current_user = User.authenticate(bearer)
    render_error("unauthorized", "missing or invalid token", :unauthorized) unless @current_user
  end

  # The back office. Without ADMIN_TOKEN set, nobody gets in.
  def authenticate_admin!
    expected = ENV["ADMIN_TOKEN"].to_s
    return if expected.present? && ActiveSupport::SecurityUtils.secure_compare(User.digest(bearer), User.digest(expected))

    render_error("unauthorized", "missing or invalid admin token", :unauthorized)
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
