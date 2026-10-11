class Link < ApplicationRecord
  CODE_FORMAT = /\A[a-zA-Z0-9_-]{4,32}\z/
  RESERVED = %w[v1 up healthz admin api].freeze
  PRIVATE_HOST = /\A(localhost|127\.|10\.|192\.168\.|169\.254\.|0\.0\.0\.0)/

  validates :code, format: { with: CODE_FORMAT }, exclusion: { in: RESERVED }
  validates :long_url, presence: true, length: { maximum: 2048 }
  validate :long_url_is_public_http

  def expired? = expires_at.present? && expires_at <= Time.current

  def as_json(*) = { code:, long_url:, short_url: "#{ENV.fetch("BASE_URL", "http://localhost:8094")}/#{code}", expires_at:, created_at: }

  private

  # Don't let people turn us into a proxy to internal machines.
  def long_url_is_public_http
    uri = URI.parse(long_url.to_s)
    errors.add(:long_url, "must be an http(s) URL") unless uri.is_a?(URI::HTTP) && uri.host.present?
    errors.add(:long_url, "must not point to a private host") if uri.host.to_s.match?(PRIVATE_HOST)
  rescue URI::InvalidURIError
    errors.add(:long_url, "is not a valid URL")
  end
end
