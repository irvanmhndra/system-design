require "resolv"

# Merchants tell us where to send webhooks. Without a check they could name an
# address inside our own network and let us knock on doors they can't reach.
module SafeAddress
  BLOCKED = %w[0.0.0.0/8 100.64.0.0/10 192.0.0.0/24 198.18.0.0/15 224.0.0.0/3 ::/128 64:ff9b::/96 2002::/16 ff00::/8].map { |range| IPAddr.new(range) }.freeze

  class Refused < StandardError; end

  module_function

  def parse(url)
    uri = URI.parse(url)
    raise Refused, "not an http(s) address" unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?

    uri
  rescue URI::InvalidURIError
    raise Refused, "not an address"
  end

  # The address to connect to. The caller must use exactly this one: a second
  # lookup of the name could give another answer.
  def resolve(uri)
    ips = Addrinfo.getaddrinfo(uri.hostname, uri.port, nil, :STREAM).map(&:ip_address).uniq
    raise Refused, "a private address" unless Pay.settings.allow_private_webhooks || ips.none? { |ip| private?(ip) }

    ips.first
  end

  def private?(ip)
    ip = IPAddr.new(ip.split("%").first).native # ::ffff:127.0.0.1 is 127.0.0.1
    ip.private? || ip.loopback? || ip.link_local? || BLOCKED.any? { |range| range.family == ip.family && range.include?(ip) }
  end
end
