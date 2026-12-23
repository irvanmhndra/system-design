class PaymentsController < ApplicationController
  before_action :authenticate!

  def index = render(json: { payments: page(merchant.payments).includes(:operations).map(&:as_public) })

  def show
    render json: payment.as_public.merge(operations: payment.operations.sort_by(&:id).map(&:as_public))
  end

  def create
    facts = { amount: amount_param, currency: currency_param, source:, description: text_param(:description, 200), capture: }
    operation = idempotent("payment", facts) { Requests.payment(merchant, **facts) }
    render_operation(operation, operation.payment.reload.as_public)
  end

  def capture_authorized
    amount = amount_param(required: false)
    operation = idempotent("capture", payment.uid, amount) { Requests.capture(payment, amount:) }
    render_operation(operation, payment.reload.as_public)
  end

  def void
    operation = idempotent("void", payment.uid) { Requests.void(payment) }
    render_operation(operation, payment.reload.as_public)
  end

  def refund
    amount = amount_param(required: false)
    operation = idempotent("refund", payment.uid, amount) { Requests.refund(payment, amount:) }
    render_operation(operation, operation.as_public)
  end

  private

  def payment = @payment ||= merchant.payments.find_by!(uid: params[:id])

  # The browser gives the card to the provider and gets a token. A card number
  # must never come here, not even into a log, so one that does is refused.
  def source
    value = params[:source]
    invalid!("source must be a token from the provider (tok_...), never a card number") unless value.is_a?(String) && value.match?(/\Atok_[a-z_0-9]{1,40}\z/) && !value.match?(/\d{12}/)
    value
  end

  def capture
    value = params.fetch(:capture, true)
    [ true, false ].include?(value) ? value : invalid!("capture must be true or false")
  end
end
