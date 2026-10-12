RSpec.configure do |c|
  c.include ActiveJob::TestHelper
  c.include ActiveSupport::Testing::TimeHelpers
  c.before { RedisStore.client.flushdb }
end

module JsonHelper
  def json = JSON.parse(response.body)
end
RSpec.configure { |c| c.include JsonHelper }

RSpec.configure do |c|
  # Partitions are created by a job in real life; tests need today's to exist.
  c.before(:suite) { Partitions.maintain! }
  c.before { Rails.cache.clear }
end
