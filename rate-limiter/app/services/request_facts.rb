# Who is asking, in the ways the rules can count by. Everything here is an
# attempt to be somebody else, until it is shown not to be.
class RequestFacts
  attr_reader :action

  def initialize(request, action)
    @request = request
    @action = action
  end

  # An unknown key isn't an identity. If it were, a new made-up key for each
  # request would be a new limit for each request.
  def by_caller = known ? "caller:#{known['id']}" : "ip:#{by_ip}"
  def plan = known&.fetch("plan", nil)

  def by_ip
    @by_ip ||= begin
      ip = address
      # Every IPv6 customer has a /64 at least: 18 quintillion addresses to hide behind.
      ip.ipv6? ? "#{ip.mask(64)}/64" : ip.to_s
    end
  end

  # "Ann@x.com " and "ann@x.com" are one account.
  def by_account
    email = @request.params["email"]
    email.unicode_normalize(:nfkc).strip.downcase.presence if email.is_a?(String) && email.valid_encoding?
  end

  def by_everyone = "everyone"

  private

  # Not request.remote_ip: that believes X-Forwarded-For also from somebody who
  # came without a proxy, and Client-IP from everybody. Whoever writes a new
  # address into the header each time would have no limit.
  #
  # From the connection backwards: each of our own proxies adds the one it talked
  # to at the end. The first that isn't ours is the client; what stands before it
  # is only what the client says.
  def address
    seen = IPAddr.new("0.0.0.0")
    [ *@request.get_header("HTTP_X_FORWARDED_FOR").to_s.scrub.split(",").last(20), @request.get_header("REMOTE_ADDR").to_s ].reverse_each do |text|
      seen = IPAddr.new(text.strip.split("%").first.to_s).native
      break unless ActionDispatch::RemoteIp::TRUSTED_PROXIES.any? { |proxy| proxy.include?(seen) }
    end
    seen
  rescue IPAddr::Error # the last good one
    seen
  end

  def known
    return @known if defined?(@known)

    key = @request.authorization.to_s.scrub[/\ABearer (\S{1,100})\z/, 1]
    @known = key && Rules.current.callers[key]
  end
end
