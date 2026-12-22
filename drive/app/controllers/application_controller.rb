class ApplicationController < ActionController::API
  # Rails would copy JSON params into params[:version] in VersionsController,
  # on top of our own ?version=.
  wrap_parameters false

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

  def page_limit = (params[:limit].presence || 100).to_i.clamp(1, 500)

  # A string from the body, or nil. Anything else ({}, [], 5) is a client bug.
  def string_param(key)
    value = params[key]
    return value if value.nil? || value.is_a?(String)

    raise AppError.new("invalid_body", "#{key} must be a string", :unprocessable_content)
  end

  def render_node(node, status: :ok) = render(json: NodeView.one(current_user, node), status:)
  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
