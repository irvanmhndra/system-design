# What every part of the app agrees on.
module Pay
  CURRENCIES = %w[USD EUR IDR SGD JPY].freeze
  MAX_AMOUNT = 99_999_999_999

  Settings = Struct.new(:provider_url, :provider_secret, :provider_timeout, :lease_seconds, :retry_seconds, :max_attempts, :hold_seconds,
                        :webhook_timeout, :webhook_retry_seconds, :webhook_attempts, :allow_private_webhooks,
                        :settlement_seconds, :settlement_grace, :admin_token, keyword_init: true)

  class << self
    attr_accessor :settings

    def uid(prefix) = "#{prefix}_#{SecureRandom.alphanumeric(22)}"

    # 1, 2, 4, 8 ... times the base, at most an hour, and never all at the same moment.
    def backoff(base, attempts) = [ base * 2**[ attempts - 1, 20 ].min, 3600 ].min * rand(0.75..1.25)
  end
end
