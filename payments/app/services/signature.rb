# "t=1766500000,v1=<hmac>": proves who sent a webhook and that nobody changed it.
# The time is signed too, so an old message can't be sent again next week.
module Signature
  TOLERANCE = 300

  module_function

  def sign(secret, body, at: Time.now.to_i) = "t=#{at},v1=#{OpenSSL::HMAC.hexdigest('SHA256', secret, "#{at}.#{body}")}"

  def valid?(header, secret, body, now: Time.now.to_i)
    at, given = header.to_s.match(/\At=(\d{1,12}),v1=(\h{64})\z/)&.captures
    return false unless at && (now - at.to_i).abs <= TOLERANCE

    ActiveSupport::SecurityUtils.secure_compare(sign(secret, body, at:), "t=#{at},v1=#{given}")
  end
end
