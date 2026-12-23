class ApplicationController < ActionController::API
  wrap_parameters false

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "not found", :not_found) }
  rescue_from(ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError) { render_error("invalid", "the request can't be read", :bad_request) }
  rescue_from(ActiveRecord::ConnectionNotEstablished) do |e|
    Rails.logger.error("#{e.class}: #{e.message}")
    response.headers["Retry-After"] = "1"
    render_error("unavailable", "try again shortly, with the same Idempotency-Key", :service_unavailable)
  end

  private

  attr_reader :merchant

  def authenticate!
    key = request.authorization.to_s[/\ABearer (sk_\w{20,60})\z/, 1]
    @merchant = key && Merchant.find_by(api_key_digest: Merchant.digest(key))
    render_error("unauthorized", "missing or invalid API key", :unauthorized) unless @merchant
  end

  def authenticate_admin!
    expected = Pay.settings.admin_token
    given = request.authorization.to_s[/\ABearer (\S+)\z/, 1]
    render_error("unauthorized", "missing or invalid token", :unauthorized) unless expected && given && ActiveSupport::SecurityUtils.secure_compare(given, expected)
  end

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_entity))

  # A JSON number without a fraction. "10.00" could mean two things, 10.5 is no
  # number of cents, and floats can't hold money.
  def amount_param(required: true)
    value = params[:amount]
    return if value.nil? && !required

    invalid!("amount must be a whole number from 1 to #{Pay::MAX_AMOUNT}, in the smallest unit of the currency") unless value.is_a?(Integer) && value.between?(1, Pay::MAX_AMOUNT)
    value
  end

  def currency_param
    Pay::CURRENCIES.include?(params[:currency]) ? params[:currency] : invalid!("currency must be one of #{Pay::CURRENCIES.join(', ')}")
  end

  def text_param(name, max, required: false)
    value = params[name]
    return if value.nil? && !required

    invalid!("#{name} must be text of 1 to #{max} characters") unless value.is_a?(String) && value.valid_encoding? && value.strip.length.between?(1, max) && !value.include?("\0")
    value.strip
  end

  # Newest first. before: the id of the last one on the page before.
  def page(scope)
    limit = params.fetch(:limit, "20").to_s
    invalid!("limit must be a number from 1 to 100") unless limit.match?(/\A([1-9]\d?|100)\z/)
    scope = scope.where(id: ...scope.find_by!(uid: params[:before].to_s).id) if params.key?(:before)
    scope.order(id: :desc).limit(limit.to_i)
  end

  # Runs one request that moves money, once for each Idempotency-Key.
  def idempotent(*request_facts, &)
    operation, replayed = Idempotency.run(merchant, request.headers["Idempotency-Key"], request_facts, &)
    response.headers["Idempotency-Replayed"] = "true" if replayed
    replayed ? Operations.resume(operation) : Operations.perform(operation)
  end

  # 202: it's on its way, and we'll tell when we know.
  def render_operation(operation, body) = render(json: body, status: operation.pending? ? :accepted : :created)

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)
end
