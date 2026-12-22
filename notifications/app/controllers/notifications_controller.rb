class NotificationsController < ApplicationController
  # 202: "I have it and will deliver it", not "it was delivered".
  def create
    notification, created = AcceptNotification.call(
      client: current_client, user_id: params[:user_id].to_s, template_key: params[:template].to_s, data: template_data,
      send_at:, idempotency_key:
    )
    render json: summary(notification), status: created ? :accepted : :ok
  end

  def show = render(json: summary(Notification.find_by!(id: params[:id], client: current_client)))

  private

  def summary(notification)
    { id: notification.id, user_id: notification.user_id, template: notification.template.key,
      created_at: notification.created_at, deliveries: notification.deliveries.map(&:summary) }
  end

  def send_at
    return if params[:send_at].nil?

    Time.iso8601(params[:send_at].to_s)
  rescue ArgumentError
    raise AppError.new("invalid_send_at", "send_at must look like 2026-12-31T09:00:00Z", :unprocessable_content)
  end

  def idempotency_key
    key = request.headers["Idempotency-Key"]
    return key if key.nil? || key.length.between?(1, 255)

    raise AppError.new("invalid_idempotency_key", "Idempotency-Key must be 1 to 255 characters", :unprocessable_content)
  end
end
