class ApplicationController < ActionController::API
  wrap_parameters false

  before_action :authenticate!, :refuse_nul!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }

  private

  attr_reader :current_client

  # Callers are other services, so an API key. We only store its hash.
  def authenticate!
    key = request.headers["Authorization"].to_s.delete_prefix("Bearer ")
    @current_client = Client.find_by(api_key_digest: Client.digest(key))
    render_error("unauthorized", "missing or invalid API key", :unauthorized) unless @current_client
  end

  def template_data
    data = params[:data] || ActionController::Parameters.new
    return data.to_unsafe_h if data.is_a?(ActionController::Parameters)

    raise AppError.new("invalid_body", "data must be an object", :unprocessable_content)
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
