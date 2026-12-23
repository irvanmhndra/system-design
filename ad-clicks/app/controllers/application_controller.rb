class ApplicationController < ActionController::API
  MAX_RANGE_MS = 86_400_000

  wrap_parameters false

  before_action :authenticate!

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "resource not found", :not_found) }
  # Without the log nothing can be taken, but nothing is lost either: the client
  # keeps its clicks and sends them again.
  rescue_from(RedisClient::Error) do |e|
    Rails.logger.error("click log unavailable: #{e.class}: #{e.message}")
    response.headers["Retry-After"] = "1"
    render_error("unavailable", "try again shortly", :service_unavailable)
  end

  private

  attr_reader :current_advertiser

  def authenticate!
    @current_advertiser = Advertiser.authenticate(request.headers["Authorization"].to_s.delete_prefix("Bearer "))
    render_error("unauthorized", "missing or invalid API key", :unauthorized) unless @current_advertiser
  end

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_entity))

  def time_param(name, default)
    return default unless params.key?(name)

    Pipeline.ms(Time.iso8601(params[name].to_s))
  rescue ArgumentError
    invalid!("#{name} must be an ISO 8601 time")
  end

  # A whole number in decimal: Integer() alone also reads "0x10" and "010" (octal).
  def integer_param(name, default)
    value = params.fetch(name, default.to_s)
    value.is_a?(String) && value.match?(/\A\d{1,9}\z/) ? value.to_i : nil
  end

  def country_param
    country = params[:country].presence or return
    country.is_a?(String) && country.match?(Ingest::COUNTRY) ? country : invalid!("country must be two capital letters")
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
