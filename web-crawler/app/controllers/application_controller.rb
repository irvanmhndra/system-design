class ApplicationController < ActionController::API
  wrap_parameters false

  before_action :authenticate!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }

  private

  def authenticate!
    key = request.headers["Authorization"].to_s.delete_prefix("Bearer ")
    return if ActiveSupport::SecurityUtils.secure_compare(key, Rails.configuration.x.api_key)

    render_error("unauthorized", "missing or invalid API key", :unauthorized)
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
