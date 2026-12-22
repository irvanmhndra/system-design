# May this go out, now? Asked right before sending and not when the request came
# in, because the answer changes: hours can pass, and someone who unsubscribed
# an hour ago must not get the message that was waiting.
module Policy
  Answer = Data.define(:action, :reason, :until)

  def self.check(delivery)
    notification = delivery.notification
    user = notification.user
    category = notification.template.category
    now = Time.current

    return skip("expired") if delivery.expires_at&.<=(now)
    return skip("no_address") if user.address(delivery.channel).blank?
    return SEND if category == "security" # login codes ignore every rule below
    return skip("opted_out") if user.preferences.exists?(category:, channel: delivery.channel, enabled: false)

    if (morning = user.quiet_until(now))
      return Answer.new(action: :defer, reason: "quiet_hours", until: morning)
    end
    # Last, because it uses up a slot.
    return skip("frequency_cap") if category == "marketing" && !FrequencyCap.take?(user.id, delivery.id)

    SEND
  end

  SEND = Answer.new(action: :send, reason: nil, until: nil)
  def self.skip(reason) = Answer.new(action: :skip, reason:, until: nil)
  private_class_method :skip
end
