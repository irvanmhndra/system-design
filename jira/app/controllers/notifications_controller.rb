class NotificationsController < ApplicationController
  # GET /v1/notifications?unread=true&limit=&before_event_id=. Newest first.
  # Ordered by event, not by notification id: fan-out jobs run concurrently, so
  # the notification for an older event can be inserted after a newer one's.
  def index
    scope = Notification.where(user: current_user).with_details.order(issue_event_id: :desc).limit(page_limit)
    scope = scope.where(read_at: nil) if params[:unread] == "true"
    scope = scope.where(issue_event_id: ...params[:before_event_id].to_i) if params[:before_event_id].present?
    render json: { notifications: scope }
  end

  # POST /v1/notifications/:id/read. Idempotent.
  def read
    notification = Notification.where(user: current_user).with_details.find(params[:id])
    notification.update!(read_at: Time.current) if notification.read_at.nil?
    render json: notification
  end
end
