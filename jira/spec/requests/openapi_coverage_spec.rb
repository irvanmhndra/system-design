require "rails_helper"

# Every route the app serves must be in the contract (and nothing extra).
RSpec.describe "OpenAPI contract coverage" do
  it "documents exactly the routes the app serves" do
    doc = YAML.load_file(OpenApiContract::SCHEMA_PATH)
    documented = doc["paths"].flat_map { |path, ops| (ops.keys - %w[parameters]).map { |verb| "#{verb.upcase} #{path}" } }

    served = Rails.application.routes.routes.filter_map do |r|
      verb = r.verb.presence or next
      path = r.path.spec.to_s.delete_suffix("(.:format)").gsub(/:(\w+)/, '{\1}')
      next if path.start_with?("/rails/") # framework routes

      "#{verb} #{path}"
    end

    expect(served - documented).to be_empty, "missing from docs/openapi.yaml: #{served - documented}"
    expect(documented - served).to be_empty, "documented but not served: #{documented - served}"
  end
end
