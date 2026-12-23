# Orders stuck in "paying": the gateway didn't answer, or our server died while
# waiting. Ask what happened and finish the job.
class SettlePaymentsJob
  include Sidekiq::Job
  sidekiq_options retry: false

  AFTER = 1.minute # longer than a charge can take

  def perform
    Order.where(status: "paying", updated_at: ..AFTER.ago).find_each do |order|
      PayOrder.finish(order, Gateway.settle(order.payment_key))
    rescue Gateway::Unknown
      next # still no answer about this one. The others shouldn't wait for it
    end
  end
end
