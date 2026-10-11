class ApplicationController < ActionController::API
  class ApiError < StandardError
    attr_reader :code, :status

    def initialize(code, message, status)
      @code = code
      @status = status
      super(message)
    end
  end

  rescue_from(ApiError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActionController::ParameterMissing) { |e| render_error("invalid_body", e.message, :unprocessable_content) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }
  rescue_from(ActiveRecord::RecordInvalid) { |e| render_error("invalid", e.record.errors.full_messages.to_sentence, :unprocessable_content) }

  private

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
