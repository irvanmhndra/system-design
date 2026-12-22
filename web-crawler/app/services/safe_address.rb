# Anyone can put a link to http://169.254.169.254/ (cloud credentials) or
# http://10.0.0.5/admin on their page and wait for us to fetch it from inside
# our network. This is SSRF. So: look up the name ourselves, refuse private
# addresses, and connect to exactly the address we checked. If Net::HTTP looked
# the name up again, it could get a different answer (DNS rebinding).
module SafeAddress
  class Refused < StandardError; end

  FORBIDDEN = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16
    198.18.0.0/15 224.0.0.0/4 240.0.0.0/4 ::/128 ::1/128 64:ff9b::/96 2002::/16 fc00::/7 fe80::/10 ff00::/8
  ].map { |range| IPAddr.new(range) }.freeze

  def self.for(uri)
    return "127.0.0.1" if Rails.configuration.x.fake_sites && uri.host.end_with?(".localhost")
    raise Refused, "port #{uri.port}" unless [ 80, 443 ].include?(uri.port)

    addresses = lookup(uri.hostname)
    addresses.find { |address| public?(address) } or raise Refused, "private address"
  end

  def self.public?(address)
    ip = IPAddr.new(address.split("%").first).native # ::ffff:10.0.0.5 is 10.0.0.5
    FORBIDDEN.none? { |range| range.family == ip.family && range.include?(ip) }
  end

  def self.lookup(host) = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address)
end
