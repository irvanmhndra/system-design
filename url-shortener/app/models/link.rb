class Link < ApplicationRecord
  CODE_FORMAT = /\A[a-zA-Z0-9_-]{4,32}\z/
  RESERVED = %w[v1 up healthz admin api].freeze
  PRIVATE_NETWORKS = %w[0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 ::1/128 fc00::/7 fe80::/10].map { IPAddr.new(it) }.freeze

  validates :code, format: { with: CODE_FORMAT }, exclusion: { in: RESERVED }
  validates :long_url, presence: true, length: { maximum: 2048 }
  validate :long_url_is_public_http

  def expired? = expires_at.present? && expires_at <= Time.current

  def as_json(*) = { code:, long_url:, short_url: "#{ENV.fetch("BASE_URL", "http://localhost:8094")}/#{code}", expires_at:, created_at: }

  private

  # Don't let a trusted-looking short link lead into somebody's own network. This
  # reads the address only: a public name can still point to a private IP. A service
  # that fetches the URL itself (for a preview) must check the IP it connects to.
  def long_url_is_public_http
    uri = URI.parse(long_url.to_s)
    errors.add(:long_url, "must be an http(s) URL") unless uri.is_a?(URI::HTTP) && uri.host.present?
    errors.add(:long_url, "must not point to a private host") if private_host?(uri.hostname.to_s.downcase)
  rescue URI::InvalidURIError
    errors.add(:long_url, "is not a valid URL")
  end

  def private_host?(host)
    return true if host == "localhost" || host.end_with?(".localhost")

    ip = IPAddr.new(host)
    PRIVATE_NETWORKS.any? { it.include?(ip) }
  rescue IPAddr::Error
    false # a name, not an address
  end
end
