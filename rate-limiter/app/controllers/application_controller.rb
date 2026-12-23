class ApplicationController < ActionController::API
  wrap_parameters false

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError) { render_error("invalid", "the request can't be read", :bad_request) }

  include RateLimited

  private

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
