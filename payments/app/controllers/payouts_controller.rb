class PayoutsController < ApplicationController
  before_action :authenticate!

  def index = render(json: { payouts: page(merchant.operations.where(kind: "payout")).map(&:as_public) })

  def create
    facts = { amount: amount_param, currency: currency_param }
    operation = idempotent("payout", facts) { Requests.payout(merchant, **facts) }
    render_operation(operation, operation.as_public)
  end
end
