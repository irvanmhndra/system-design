RSpec.configure do |c|
  c.include ActiveJob::TestHelper
  c.include ActiveSupport::Testing::TimeHelpers
end

module JsonHelper
  def json = JSON.parse(response.body)
end
RSpec.configure { |c| c.include JsonHelper }
