class ApplicationController < ActionController::API
  wrap_parameters false

  before_action :authenticate!, :refuse_nul!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }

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

  # JSON can carry a NUL character, Postgres text can't. Without this it's a 500.
  def refuse_nul!
    raise AppError.new("invalid_body", "text can't contain NUL characters", :unprocessable_content) if nul?(params.to_unsafe_h)
  end

  def nul?(value)
    case value
    when String then value.include?("\0")
    when Array then value.any? { |item| nul?(item) }
    when Hash then value.any? { |key, item| nul?(key) || nul?(item) }
    end
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
