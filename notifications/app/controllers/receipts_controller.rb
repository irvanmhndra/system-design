# Providers call this later: "it arrived" or "it bounced". Anyone can find this
# URL, so the signature is checked before anything else.
class ReceiptsController < ApplicationController
  skip_before_action :authenticate!

  MAX_AGE = 5.minutes

  def create
    return render_error("invalid_signature", "bad or old signature", :unauthorized) unless signed?

    status = { "delivered" => "delivered", "bounced" => "bounced" }[params[:event]] or
      raise AppError.new("invalid_event", "event must be delivered or bounced", :unprocessable_content)

    # Receipts repeat, arrive late, and can even beat our own "sent" update
    # (that's why "sending" is here). Only these two states can move on, so a
    # repeat changes nothing. Unknown ids get 204 too: a retry wouldn't help.
    Delivery.where(id: params[:reference].to_s, provider: params[:provider], status: %w[sending sent])
            .update_all(status:, leased_until: nil, sent_at: Arel.sql("COALESCE(sent_at, now())"), updated_at: Time.current)
    head :no_content
  end

  # timestamp + body, so a recorded request can't be replayed next week.
  def self.sign(timestamp, body)
    OpenSSL::HMAC.hexdigest("SHA256", Rails.configuration.x.webhook_secret, "#{timestamp}.#{body}")
  end

  private

  def signed?
    timestamp = request.headers["X-Timestamp"].to_s
    return false unless (Time.current.to_i - timestamp.to_i).abs <= MAX_AGE

    ActiveSupport::SecurityUtils.secure_compare(self.class.sign(timestamp, request.raw_post), request.headers["X-Signature"].to_s)
  end
end
