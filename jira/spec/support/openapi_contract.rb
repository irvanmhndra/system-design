# The API contract (docs/openapi.yaml) is enforced, not just documented:
# every response produced by a request spec is validated against it. Add a
# field, change a status or an enum without updating the spec -> red test.
require "committee"

module OpenApiContract
  SCHEMA_PATH = Rails.root.join("docs/openapi.yaml").to_s
  OPTIONS = {
    schema: Committee::Drivers.load_from_file(SCHEMA_PATH, parser_options: { strict_reference_validation: true }),
    validate_success_only: false, # error bodies are part of the contract too
    parse_response_by_content_type: true
  }.freeze

  # Committee's test helpers expect these three methods.
  Check = Struct.new(:request_object, :response_data) do
    include Committee::Test::Methods
    def committee_options = OPTIONS
  end

  # Hooked into every integration request (get/post/... in request specs).
  module Session
    def process(...)
      super.tap do
        Check.new(request, [ response.status, response.headers, response.body ])
             .assert_response_schema_confirm(response.status)
      end
    end
  end
end

RSpec.configure do |config|
  config.before(:suite) { ActionDispatch::Integration::Session.prepend(OpenApiContract::Session) }
end
