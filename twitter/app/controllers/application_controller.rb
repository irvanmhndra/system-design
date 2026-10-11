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

  # "Authorization: Bearer <token>" -> the user, or nil.
  def current_user
    return @current_user if defined?(@current_user)

    @current_user = User.authenticate(request.authorization.to_s[/\ABearer (.+)\z/, 1])
  end

  def authenticate! = current_user || raise(ApiError.new("unauthorized", "missing or invalid token", :unauthorized))

  # ?before=<tweet id>&limit=20 — keyset pagination (no OFFSET: page 500 is as
  # fast as page 1, and new tweets don't shift what you've already seen).
  def page_params
    before = params[:before].presence && (Integer(params[:before], exception: false) || raise(ApiError.new("invalid_cursor", "before must be a tweet id", :bad_request)))
    { before:, limit: params.fetch(:limit, 20).to_i.clamp(1, 100) }
  end

  def render_page(ids, next_cursor)
    render json: { tweets: TweetList.render(ids, viewer: current_user), next_cursor: next_cursor&.to_s }
  end

  def find_user = User.find_by!(handle: params[:handle].to_s.downcase)

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
