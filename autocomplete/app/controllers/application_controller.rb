class ApplicationController < ActionController::API
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  wrap_parameters false

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "not found", :not_found) }
  rescue_from(ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError) { render_error("invalid", "the request can't be read", :bad_request) }
  rescue_from(RedisClient::Error, ActiveRecord::ConnectionNotEstablished) do |e|
    Rails.logger.error("#{e.class}: #{e.message}")
    response.headers["Retry-After"] = "1"
    render_error("unavailable", "try again shortly", :service_unavailable)
  end

  private

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_entity))

  # The search box as it is: any text, also an empty one.
  def typed
    value = params[:q]
    invalid!("q must be text") unless value.is_a?(String)
    Typeahead.prefix(value)
  end

  def limit
    value = params.fetch(:limit, "8")
    invalid!("limit must be a number from 1 to 10") unless value.is_a?(String) && value.match?(/\A([1-9]|10)\z/)
    value.to_i
  end

  # Made up by the browser. In a header, because addresses end up in logs.
  def session_id
    value = request.headers["X-Session-Id"].to_s
    invalid!("the X-Session-Id header must be a UUID") unless value.match?(UUID)
    value.downcase
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
