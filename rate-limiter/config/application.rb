require_relative "boot"

require "rails"
# Pick the frameworks you want:
# require "active_storage/engine"
require "action_controller/railtie"
# require "action_mailer/railtie"
# require "action_mailbox/engine"
# require "action_text/engine"
require "action_view/railtie"
# require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module RateLimiterApp
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    config.time_zone = "UTC"

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # Only loads a smaller set of middleware suitable for API only apps.
    # Middleware like session, flash, cookies can be added back manually.
    # Skip views, helpers and assets when generating a new resource.
    config.api_only = true

    # Rails would answer 500 when Client-IP and X-Forwarded-For contradict each
    # other. The limits read neither blindly, see RequestFacts#address.
    config.action_dispatch.ip_spoofing_check = false

    # What fails before a controller has it (an unknown address, a query string
    # that isn't text) gets an answer in the same form as every other error.
    config.exceptions_app = lambda do |env|
      status = env["PATH_INFO"].delete("/").to_i
      code, message = { 400 => [ "invalid", "the request can't be read" ], 404 => [ "not_found", "not found" ] }
                      .fetch(status) { status < 500 ? [ "invalid", Rack::Utils::HTTP_STATUS_CODES[status].to_s ] : [ "internal", "something went wrong" ] }
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(error: { code:, message: }) ] ]
    end
  end
end
