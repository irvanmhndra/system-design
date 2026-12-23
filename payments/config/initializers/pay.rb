# Settings from the environment, so that the demo and the specs can make
# everything faster. to_prepare: it runs again after development reloads the code.
Rails.application.config.to_prepare do
  production = Rails.env.production?
  Pay.settings = Pay::Settings.new(
    provider_url: ENV.fetch("PROVIDER_URL", "http://127.0.0.1:8117"),
    # Shared with the provider: our key for its API, and what it signs webhooks with.
    provider_secret: ENV["PROVIDER_SECRET"].presence || (production ? raise("PROVIDER_SECRET is missing") : "dev-provider-secret"),
    provider_timeout: Float(ENV.fetch("PROVIDER_TIMEOUT", 5)),
    lease_seconds: Float(ENV.fetch("LEASE_SECONDS", 30)),
    retry_seconds: Float(ENV.fetch("RETRY_SECONDS", 2)),
    max_attempts: Integer(ENV.fetch("MAX_ATTEMPTS", 12)),
    hold_seconds: Float(ENV.fetch("HOLD_SECONDS", production ? 7 * 86_400 : 60)),
    webhook_timeout: Float(ENV.fetch("WEBHOOK_TIMEOUT", 5)),
    webhook_retry_seconds: Float(ENV.fetch("WEBHOOK_RETRY_SECONDS", 5)),
    webhook_attempts: Integer(ENV.fetch("WEBHOOK_ATTEMPTS", 10)),
    allow_private_webhooks: ENV.fetch("ALLOW_PRIVATE_WEBHOOKS", production ? "0" : "1") == "1",
    settlement_seconds: Float(ENV.fetch("SETTLEMENT_SECONDS", 10)),
    settlement_grace: Float(ENV.fetch("SETTLEMENT_GRACE", 300)),
    # No default in production: without ADMIN_TOKEN the admin API refuses everybody.
    admin_token: ENV["ADMIN_TOKEN"].presence || ("dev-admin-token" unless production)
  )
end
