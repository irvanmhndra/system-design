RSpec.configure do |c|
  c.include ActiveJob::TestHelper
  c.include ActiveSupport::Testing::TimeHelpers
  c.before { RedisStore.client.flushdb }
end

module JsonHelper
  def json = JSON.parse(response.body)
end
RSpec.configure { |c| c.include JsonHelper }
