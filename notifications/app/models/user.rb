class User < ApplicationRecord
  has_many :preferences

  def address(channel) = { "email" => email, "sms" => phone, "push" => push_token }.fetch(channel)

  # The end of the quiet period `time` falls in, or nil. 22 to 7 crosses
  # midnight; the time zone decides what 22:00 means, daylight saving included.
  def quiet_until(time)
    return unless quiet_from

    local = time.in_time_zone(time_zone)
    quiet = quiet_from < quiet_to ? local.hour.between?(quiet_from, quiet_to - 1) : (local.hour >= quiet_from || local.hour < quiet_to)
    return unless quiet

    ends = local.change(hour: quiet_to)
    ends > local ? ends : (local + 1.day).change(hour: quiet_to)
  end
end
