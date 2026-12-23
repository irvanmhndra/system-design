class ApplicationController < ActionController::API
  PAGE = 20

  wrap_parameters false

  before_action :authenticate!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "not found", :not_found) }
  rescue_from(RedisClient::Error) do |e|
    Rails.logger.error("redis: #{e.class}: #{e.message}")
    response.headers["Retry-After"] = "1"
    render_error("unavailable", "try again shortly", :service_unavailable)
  end

  private

  attr_reader :current_user

  def authenticate!
    @current_user = User.authenticate(bearer)
    render_error("unauthorized", "missing or invalid token", :unauthorized) unless @current_user
  end

  # For what anybody may see, and the owner sees more of.
  def authenticate_if_present!
    return if bearer.nil?

    authenticate!
  end

  def bearer = request.authorization.to_s[/\ABearer (\S+)\z/, 1]

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_entity))

  def string_param(name, max:, required: false)
    value = params[name]
    return nil if value.nil? && !required
    invalid!("#{name} must be text of at most #{max} characters") unless value.is_a?(String) && value.length <= max && (!required || value.strip.present?)

    value
  end

  # Keyset pagination: "older than this one". Pages don't shift when new videos
  # arrive, and page 1,000 costs what page 1 costs.
  def page(scope)
    if params[:cursor].present?
      at, id = Base64.urlsafe_decode64(params[:cursor].to_s).split(",", 2)
      scope = scope.where("(videos.created_at, videos.id) < (?, ?)", Time.iso8601(at), Integer(id, 10))
    end
    videos = scope.order(created_at: :desc, id: :desc).limit(PAGE + 1).to_a
    last = videos[PAGE - 1] if videos.size > PAGE
    [ videos.first(PAGE), last && Base64.urlsafe_encode64("#{last.created_at.iso8601(6)},#{last.id}", padding: false) ]
  rescue ArgumentError, TypeError
    invalid!("cursor is not one this API gave out")
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
