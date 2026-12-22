# Takes the request and saves it, nothing more: sending happens later. The rows
# are the promise. Once this commits, the notification can't get lost.
module AcceptNotification
  INDEX = "index_notifications_idempotency"

  # Returns [notification, created?]
  def self.call(client:, user_id:, template_key:, data: {}, send_at: nil, idempotency_key: nil)
    fingerprint = Digest::SHA256.hexdigest([ user_id, template_key, data, send_at ].to_json)
    if (existing = find(client, idempotency_key))
      return [ replay(existing, fingerprint), false ]
    end

    user = User.find(user_id)
    template = Template.find_by!(key: template_key)
    template.check!(data)
    notification = Notification.transaction do
      Notification.create!(client:, user:, template:, data:, idempotency_key:, request_fingerprint: fingerprint).tap do |created|
        Delivery.insert_all!(deliveries_for(created.id, template, due_at: send_at || Time.current))
      end
    end
    nudge
    [ notification, true ]
  rescue ActiveRecord::RecordNotUnique => e
    raise unless e.message.include?(INDEX)

    [ replay(find(client, idempotency_key), fingerprint), false ]
  end

  def self.deliveries_for(notification_id, template, due_at:)
    template.channels.map do |channel|
      { notification_id:, channel:, priority: template.priority, due_at:, expires_at: template.ttl_seconds && (due_at + template.ttl_seconds) }
    end
  end

  # Dispatch now instead of at the next tick. If Redis is down that's fine: the
  # row is saved, and the cron finds it.
  def self.nudge
    DispatchJob.perform_async
  rescue RedisClient::Error => e
    Rails.logger.warn("Redis is down, the notification waits for the next tick: #{e.message}")
  end

  def self.find(client, key) = key && Notification.find_by(client:, idempotency_key: key)
  private_class_method :find

  def self.replay(notification, fingerprint)
    return notification if notification.request_fingerprint == fingerprint

    raise AppError.new("idempotency_key_reused", "this Idempotency-Key was used for a different notification", :conflict)
  end
  private_class_method :replay
end
